// SPDX-License-Identifier: GPL-3.0-or-later
using System;
using System.IO;
using UnityEditor;
using UnityEditor.SceneManagement;
using UnityEditor.Build.Reporting;
using UnityEngine;
using UnityEngine.Rendering;
using UnityEngine.Video;

public static class BuildWindowsVideoMediaProbe
{
    public static void Build()
    {
        const string expectedVersion = "2019.3.15f1";
        const string scenePath = "Assets/VideoProbe.unity";
        if (Application.unityVersion != expectedVersion)
            throw new InvalidOperationException("Use Unity " + expectedVersion);

        var clip = AssetDatabase.LoadAssetAtPath<VideoClip>("Assets/Probe.mp4");
        if (!clip)
            throw new InvalidOperationException("Copy the generated clip.mp4 to Assets/Probe.mp4");

        var scene = EditorSceneManager.NewScene(NewSceneSetup.DefaultGameObjects);
        var gameObject = new GameObject("Windows video probe");
        var player = gameObject.AddComponent<VideoPlayer>();
        player.playOnAwake = false;
        player.source = VideoSource.VideoClip;
        player.clip = clip;
        player.renderMode = VideoRenderMode.APIOnly;
        player.audioOutputMode = VideoAudioOutputMode.AudioSource;
        player.controlledAudioTrackCount = 1;
        player.EnableAudioTrack(0, true);
        player.SetTargetAudioSource(0, gameObject.AddComponent<AudioSource>());
        gameObject.AddComponent<WindowsVideoMediaProbe>();
        EditorSceneManager.SaveScene(scene, scenePath);

        const BuildTarget target = BuildTarget.StandaloneWindows64;
        PlayerSettings.SetUseDefaultGraphicsAPIs(target, false);
        PlayerSettings.SetGraphicsAPIs(target, new[] { GraphicsDeviceType.Direct3D11 });
        var output = Path.Combine("Build", "WindowsVideoMediaProbe.exe");
        Directory.CreateDirectory("Build");
        var result = BuildPipeline.BuildPlayer(new[] { scenePath }, output, target, BuildOptions.None);
        if (result.summary.result != BuildResult.Succeeded)
            throw new InvalidOperationException("Windows player build failed: " + result.summary.result);
    }
}
