// SPDX-License-Identifier: GPL-3.0-or-later
using UnityEngine;
using UnityEngine.Video;

[RequireComponent(typeof(VideoPlayer))]
public sealed class WindowsVideoMediaProbe : MonoBehaviour
{
    private bool finished;
    private long firstFrame = -1;
    private float started;

    private void Start()
    {
        var player = GetComponent<VideoPlayer>();
        player.errorReceived += (_, message) => Finish(1, message);
        player.prepareCompleted += source => source.Play();
        player.sendFrameReadyEvents = true;
        player.frameReady += OnFrame;
        started = Time.realtimeSinceStartup;
        player.Prepare();
    }

    private void Update()
    {
        if (Time.realtimeSinceStartup - started > 25)
            Finish(1, "Timed out waiting for decoded frames");
    }

    private void OnFrame(VideoPlayer player, long frame)
    {
        if (!player.texture || player.texture.width != 1920 || player.texture.height != 1080)
            return;
        if (firstFrame < 0)
            firstFrame = frame;
        else if (frame > firstFrame)
            Finish(0, "Prepared embedded clip and received consecutive decoded textures");
    }

    private void Finish(int status, string message)
    {
        if (finished) return;
        finished = true;
        Debug.Log("[WindowsVideoMediaProbe] " + (status == 0 ? "PASS " : "FAIL ") + message);
        Application.Quit(status);
    }
}
