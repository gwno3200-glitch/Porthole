/* SPDX-License-Identifier: GPL-3.0-or-later */
#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mftransform.h>
#include <stdio.h>
#include <string.h>

enum { CLIP_OFFSET = 4096, RESOURCE_TRAILER = 32, WIDTH = 1920, HEIGHT = 1080 };

HRESULT WINAPI MFCreateMFByteStreamOnStream(IStream *stream, IMFByteStream **bytestream);
DEFINE_MEDIATYPE_GUID(PROBE_ABGR32, 32 /* D3DFMT_A8B8G8R8 */);

static BOOL check(const char *step, HRESULT hr)
{
    printf("%s = 0x%08lx\n", step, (unsigned long)(DWORD)hr);
    return SUCCEEDED(hr);
}

static void print_guid(const GUID *guid)
{
    WCHAR value[40];
    StringFromGUID2(guid, value, ARRAYSIZE(value));
    printf("%ls", value);
}

/* Feed MF a seekable stream beginning at the clip, as with embedded video. */
static HRESULT open_clip(const char *path, IMFByteStream **bytes)
{
    IMFAttributes *attrs = NULL;
    IStream *stream = NULL;
    HGLOBAL data = NULL;
    ULARGE_INTEGER length;
    HRESULT hr = E_FAIL;
    long size;
    void *buffer;
    FILE *file;

    if (!(file = fopen(path, "rb"))) return HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
    if (fseek(file, 0, SEEK_END) || (size = ftell(file)) <= CLIP_OFFSET + RESOURCE_TRAILER
            || fseek(file, CLIP_OFFSET, SEEK_SET)) goto done;
    length.QuadPart = size - CLIP_OFFSET - RESOURCE_TRAILER;
    if (!(data = GlobalAlloc(GMEM_MOVEABLE, (SIZE_T)length.QuadPart))) goto done;
    if (!(buffer = GlobalLock(data))) goto done;
    size = (long)fread(buffer, 1, (SIZE_T)length.QuadPart, file);
    GlobalUnlock(data);
    if ((ULONGLONG)size != length.QuadPart) goto done;
    if (FAILED(hr = CreateStreamOnHGlobal(data, TRUE, &stream))) goto done;
    data = NULL;
    if (FAILED(hr = IStream_SetSize(stream, length))) goto done;
    if (FAILED(hr = MFCreateMFByteStreamOnStream(stream, bytes))) goto done;
    if (FAILED(hr = IMFByteStream_QueryInterface(*bytes, &IID_IMFAttributes, (void **)&attrs))) goto done;
    if (FAILED(hr = IMFAttributes_SetString(attrs, &MF_BYTESTREAM_CONTENT_TYPE, L"video/mp4"))) goto done;
    hr = IMFAttributes_SetString(attrs, &MF_BYTESTREAM_ORIGIN_NAME, L"sharedassets1.resource");

done:
    if (attrs) IMFAttributes_Release(attrs);
    if (stream) IStream_Release(stream);
    if (data) GlobalFree(data);
    fclose(file);
    return hr;
}

static void list_mfts(GUID category, const GUID *input, const GUID *output)
{
    MFT_REGISTER_TYPE_INFO in = {MFMediaType_Video, *input}, out = {MFMediaType_Video, *output};
    IMFTransform *transform;
    IMFActivate **activates;
    UINT32 count, i;
    GUID clsid;

    if (!check("MFTEnumEx", MFTEnumEx(category, 0, &in, &out, &activates, &count))) return;
    printf("  %u candidate(s)\n", count);
    for (i = 0; i < count; ++i)
    {
        if (SUCCEEDED(IMFActivate_GetGUID(activates[i], &MFT_TRANSFORM_CLSID_Attribute, &clsid)))
        {
            printf("  ");
            print_guid(&clsid);
            printf(" ");
        }
        if (check("ActivateObject", IMFActivate_ActivateObject(activates[i], &IID_IMFTransform, (void **)&transform)))
            IMFTransform_Release(transform);
        IMFActivate_Release(activates[i]);
    }
    CoTaskMemFree(activates);
}

static BOOL read_sample(IMFSourceReader *reader, DWORD stream, DWORD minimum_size)
{
    unsigned int attempt;
    for (attempt = 0; attempt < 90; ++attempt)
    {
        IMFSample *sample = NULL;
        LONGLONG timestamp;
        DWORD flags, size;
        HRESULT hr = IMFSourceReader_ReadSample(reader, stream, 0, NULL, &flags, &timestamp, &sample);
        if (!check("ReadSample", hr)) return FALSE;
        if (sample)
        {
            hr = IMFSample_GetTotalLength(sample, &size);
            IMFSample_Release(sample);
            if (!check("GetTotalLength", hr)) return FALSE;
            printf("  sample bytes=%lu pts=%lld\n", (unsigned long)size, (long long)timestamp);
            return size >= minimum_size;
        }
        if (flags & (MF_SOURCE_READERF_ENDOFSTREAM | MF_SOURCE_READERF_ERROR)) break;
    }
    return FALSE;
}

static BOOL check_forwarding(IMFTransform *transform)
{
    MFT_OUTPUT_DATA_BUFFER output = {0};
    IMFSample *sample = NULL;
    DWORD status;
    BOOL success = FALSE;

    if (!check("Create a sample for the forwarding test", MFCreateSample(&sample))
            || !check("Set forwarding test time", IMFSample_SetSampleTime(sample, 1234))
            || !check("MFT ProcessInput", IMFTransform_ProcessInput(transform, 0, sample, 0))
            || !check("MFT drain", IMFTransform_ProcessMessage(transform, MFT_MESSAGE_COMMAND_DRAIN, 0))
            || !check("MFT ProcessOutput", IMFTransform_ProcessOutput(transform, 0, 1, &output, &status)))
        goto done;
    if (output.pSample != sample) goto done;
    IMFSample_Release(output.pSample);
    output.pSample = NULL;
    if (!check("MFT ProcessInput before flush", IMFTransform_ProcessInput(transform, 0, sample, 0))
            || !check("MFT flush", IMFTransform_ProcessMessage(transform, MFT_MESSAGE_COMMAND_FLUSH, 0)))
        goto done;
    success = IMFTransform_ProcessOutput(transform, 0, 1, &output, &status) == MF_E_TRANSFORM_NEED_MORE_INPUT
            && !output.pSample;
    printf("Forwarding preserves sample identity and flush drops queued input: %s\n", success ? "PASS" : "FAIL");

done:
    if (output.pEvents) IMFCollection_Release(output.pEvents);
    if (output.pSample) IMFSample_Release(output.pSample);
    if (sample) IMFSample_Release(sample);
    return success;
}

/* The checked Unity 2019.3.15f1 Win64 player uses the numeric video index,
 * GUID_NULL and IID_IMFTransform after SetCurrentMediaType. */
static BOOL unity_get_video_transform(IMFSourceReader *reader, const GUID *subtype,
        IMFDXGIDeviceManager *manager)
{
    static const GUID null_service = {0};
    IMFVideoSampleAllocatorEx *allocator = NULL;
    IMFAttributes *attrs = NULL, *output_attrs = NULL;
    IMFMediaType *type = NULL;
    IMFTransform *transform = NULL;
    IMFSample *surface = NULL;
    GUID actual;
    UINT64 size;
    UINT32 count;
    BOOL success = FALSE;

    if (!check("GetServiceForStream(0, GUID_NULL, IID_IMFTransform)",
            IMFSourceReader_GetServiceForStream(reader, 0, &null_service, &IID_IMFTransform, (void **)&transform)))
        goto done;
    if (!transform || !check("IMFTransform::GetInputCurrentType(0)",
            IMFTransform_GetInputCurrentType(transform, 0, &type))
            || !check("Get transform input subtype", IMFMediaType_GetGUID(type, &MF_MT_SUBTYPE, &actual))
            || !IsEqualGUID(&actual, subtype)) goto done;
    IMFMediaType_Release(type);
    type = NULL;
    if (manager && check("Optional GetOutputStreamAttributes(0)",
            IMFTransform_GetOutputStreamAttributes(transform, 0, &output_attrs)))
    {
        IMFAttributes_SetUINT32(output_attrs, &MF_SA_D3D11_USAGE, D3D11_USAGE_DEFAULT);
        IMFAttributes_SetUINT32(output_attrs, &MF_SA_D3D11_BINDFLAGS, 0x208);
        IMFAttributes_SetUINT32(output_attrs, &MF_SA_D3D11_SHARED_WITHOUT_MUTEX, TRUE);
    }
    if (!transform || !check("IMFTransform::GetOutputCurrentType(0)",
            IMFTransform_GetOutputCurrentType(transform, 0, &type))) goto done;
    if (!check("Get transform output subtype", IMFMediaType_GetGUID(type, &MF_MT_SUBTYPE, &actual))
            || !IsEqualGUID(&actual, subtype)
            || !check("Get transform output size", IMFMediaType_GetUINT64(type, &MF_MT_FRAME_SIZE, &size))
            || size != ((UINT64)WIDTH << 32 | HEIGHT)) goto done;
    IMFMediaType_Release(type);
    type = NULL;
    if (!check("IMFTransform::GetAttributes", IMFTransform_GetAttributes(transform, &attrs))
            || !check("Get MF_SA_MINIMUM_OUTPUT_SAMPLE_COUNT",
                IMFAttributes_GetUINT32(attrs, &MF_SA_MINIMUM_OUTPUT_SAMPLE_COUNT, &count)) || !count) goto done;
    printf("  transform output sample count=%u\n", count);
    IMFAttributes_Release(attrs);
    attrs = NULL;
    if (!check_forwarding(transform)) goto done;

    if (manager)
    {
        /* Unity uses a separate ARGB32 texture pool, even for a YUV reader. */
        if (!check("MFCreateVideoSampleAllocatorEx", MFCreateVideoSampleAllocatorEx(&IID_IMFVideoSampleAllocatorEx,
                (void **)&allocator))
                || !check("Unity allocator SetDirectXManager", IMFVideoSampleAllocatorEx_SetDirectXManager(allocator,
                    (IUnknown *)manager))
                || !check("Create allocator type", MFCreateMediaType(&type))
                || FAILED(IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video))
                || FAILED(IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, &MFVideoFormat_ARGB32))
                || FAILED(IMFMediaType_SetUINT64(type, &MF_MT_FRAME_SIZE, size))
                || !check("Create Unity allocator attributes", MFCreateAttributes(&attrs, 4))
                || !check("Unity InitializeSampleAllocatorEx",
                    IMFVideoSampleAllocatorEx_InitializeSampleAllocatorEx(allocator, 0, count, attrs, type))
                || !check("Unity AllocateSample", IMFVideoSampleAllocatorEx_AllocateSample(allocator, &surface)))
            goto done;
    }
    success = TRUE;

done:
    if (surface) IMFSample_Release(surface);
    if (allocator) IMFVideoSampleAllocatorEx_Release(allocator);
    if (attrs) IMFAttributes_Release(attrs);
    if (output_attrs) IMFAttributes_Release(output_attrs);
    if (type) IMFMediaType_Release(type);
    if (transform) IMFTransform_Release(transform);
    return success;
}

static BOOL test_output(const char *path, const GUID *subtype, unsigned int bytes_per_pixel_x2,
        IMFAttributes *options, BOOL get_transform, IMFDXGIDeviceManager *manager)
{
    const DWORD video = MF_SOURCE_READER_FIRST_VIDEO_STREAM;
    const DWORD audio = MF_SOURCE_READER_FIRST_AUDIO_STREAM;
    IMFMediaType *requested = NULL, *current = NULL;
    IMFSourceReader *reader = NULL;
    IMFByteStream *bytes = NULL;
    GUID actual;
    UINT64 size, rate;
    DWORD i;
    BOOL success = FALSE, transform_ok = TRUE;
    HRESULT hr;

    printf("Requesting ");
    print_guid(subtype);
    printf("\n");
    if (!check("Open embedded MP4 byte stream", open_clip(path, &bytes))
            || !check("MFCreateSourceReaderFromByteStream", MFCreateSourceReaderFromByteStream(bytes, options, &reader)))
        goto done;

    for (i = 0; SUCCEEDED(IMFSourceReader_GetNativeMediaType(reader, video, i, &current)); ++i)
    {
        if (SUCCEEDED(IMFMediaType_GetGUID(current, &MF_MT_SUBTYPE, &actual)))
        {
            printf("  native[%lu] = ", (unsigned long)i);
            print_guid(&actual);
            printf("\n");
        }
        IMFMediaType_Release(current);
        current = NULL;
    }

    if (!check("MFCreateMediaType", MFCreateMediaType(&requested))
            || !check("Set major type", IMFMediaType_SetGUID(requested, &MF_MT_MAJOR_TYPE, &MFMediaType_Video))
            || !check("Set subtype", IMFMediaType_SetGUID(requested, &MF_MT_SUBTYPE, subtype))) goto done;

    hr = IMFSourceReader_SetCurrentMediaType(reader, video, NULL, requested);
    if (!check("SetCurrentMediaType(first video)", hr))
    {
        printf("I420 to requested video processor\n");
        list_mfts(MFT_CATEGORY_VIDEO_PROCESSOR, &MFVideoFormat_I420, subtype);
        printf("H.264 to requested decoder\n");
        list_mfts(MFT_CATEGORY_VIDEO_DECODER, &MFVideoFormat_H264, subtype);
        goto done;
    }
    if (!check("GetCurrentMediaType(first video)", IMFSourceReader_GetCurrentMediaType(reader, video, &current))
            || FAILED(IMFMediaType_GetGUID(current, &MF_MT_SUBTYPE, &actual)) || !IsEqualGUID(&actual, subtype)
            || FAILED(IMFMediaType_GetUINT64(current, &MF_MT_FRAME_SIZE, &size))
            || size != ((UINT64)WIDTH << 32 | HEIGHT)
            || FAILED(IMFMediaType_GetUINT64(current, &MF_MT_FRAME_RATE, &rate))
            || !(DWORD)rate || (rate >> 32) != 60ULL * (DWORD)rate) goto done;

    if (get_transform)
        transform_ok = unity_get_video_transform(reader, subtype, manager);

    IMFMediaType_Release(current);
    current = NULL;
    IMFMediaType_Release(requested);
    requested = NULL;
    if (!check("Create float audio type", MFCreateMediaType(&requested))
            || FAILED(IMFMediaType_SetGUID(requested, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio))
            || FAILED(IMFMediaType_SetGUID(requested, &MF_MT_SUBTYPE, &MFAudioFormat_Float))
            || !check("SetCurrentMediaType(first audio)", IMFSourceReader_SetCurrentMediaType(reader, audio, NULL, requested)))
        goto done;

    success = read_sample(reader, video, bytes_per_pixel_x2 * WIDTH * HEIGHT / 2) && read_sample(reader, audio, 1);
    success = success && transform_ok;

done:
    if (current) IMFMediaType_Release(current);
    if (requested) IMFMediaType_Release(requested);
    if (reader) IMFSourceReader_Release(reader);
    if (bytes) IMFByteStream_Release(bytes);
    printf("%s\n", success ? "PASS" : "FAIL");
    return success;
}

int main(int argc, char **argv)
{
    static const struct { GUID subtype; unsigned int size_x2; } cases[] = {
        {MFVideoFormat_I420, 3}, {MFVideoFormat_NV12, 3}, {MFVideoFormat_YUY2, 4},
        {MFVideoFormat_RGB32, 8}, {MFVideoFormat_ARGB32, 8}, {PROBE_ABGR32, 8},
    };
    IMFAttributes *options = NULL;
    IMFDXGIDeviceManager *manager = NULL;
    ID3D11Device *device = NULL;
    UINT token, i;
    unsigned int failures = 0;
    BOOL dxgi, get_transform, unity, advanced;
    const char *mode = argc == 3 ? argv[2] : "";

    advanced = !strcmp(mode, "--unity-advanced");
    unity = advanced || !strcmp(mode, "--unity");
    dxgi = unity || !strcmp(mode, "--dxgi");
    get_transform = unity || !strcmp(mode, "--get-transform");
    if (argc < 2 || argc > 3 || (*mode && !dxgi && !get_transform && strcmp(mode, "--basic")))
    {
        fprintf(stderr, "usage: reader.exe sharedassets1.resource [--basic|--dxgi|--get-transform|--unity|--unity-advanced]\n");
        return 2;
    }
    if (!check("CoInitializeEx", CoInitializeEx(NULL, COINIT_MULTITHREADED))) return 2;
    if (!check("MFStartup", MFStartup(MF_VERSION, MFSTARTUP_FULL)))
    {
        CoUninitialize();
        return 2;
    }
    if (!check("MFCreateAttributes", MFCreateAttributes(&options, 2))
            || (advanced && !check("Enable advanced video processing", IMFAttributes_SetUINT32(options,
                &MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, TRUE)))) goto error;
    if (dxgi)
    {
        if (!check("D3D11CreateDevice", D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                NULL, 0, D3D11_SDK_VERSION, &device, NULL, NULL))
                || !check("MFCreateDXGIDeviceManager", MFCreateDXGIDeviceManager(&token, &manager))
                || !check("ResetDevice", IMFDXGIDeviceManager_ResetDevice(manager, (IUnknown *)device, token))
                || !check("Set DXGI manager", IMFAttributes_SetUnknown(options, &MF_SOURCE_READER_D3D_MANAGER,
                        (IUnknown *)manager))) goto error;
    }
    else if (!strcmp(mode, "--basic") && !check("Enable video processing",
            IMFAttributes_SetUINT32(options, &MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE))) goto error;

    /* DXGI's I420 allocator limitation is covered by --dxgi. */
    for (i = unity ? 1 : 0; i < ARRAYSIZE(cases); ++i)
        failures += !test_output(argv[1], &cases[i].subtype, dxgi ? 0 : cases[i].size_x2, options,
                get_transform, unity ? manager : NULL);
    goto done;

error:
    failures = 1;
done:
    if (options) IMFAttributes_Release(options);
    if (manager) IMFDXGIDeviceManager_Release(manager);
    if (device) ID3D11Device_Release(device);
    MFShutdown();
    CoUninitialize();
    return !!failures;
}
