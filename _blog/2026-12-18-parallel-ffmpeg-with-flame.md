---
layout: blog
title: "Parallel FFmpeg Processing with One Flame Agent Session"
date: 2026-12-18
description: "Upload a video once, encode independent time ranges through one Flame Agent session, and merge the results through a shared NFS volume."
categories: ["Flame", "Media Processing"]
tags: ["flamepy", "ffmpeg", "agent", "volumes"]
# Logo: Hervé Flores, via https://commons.wikimedia.org/wiki/File:FFmpeg_Logo_new.svg
thumbnail: "/images/ffmpeg-logo.svg"
thumbnail_alt: "FFmpeg logo"
thumbnail_fit: "contain"
---

A video preview pipeline has a useful boundary for parallel work: each time range can be resized and encoded independently. The [FFmpeg example](https://github.com/xflops/flame/tree/main/examples/ffmpeg) uses one Flame Agent session to submit those ranges, then combines their outputs into a 640-pixel-wide H.264 MP4. A shared volume carries the media between tasks, and Flame carries the shell commands and their results.

This keeps the client small. It uploads the original file once, submits all segment commands before waiting, and downloads the finished video and an `ffprobe` JSON report. FFmpeg runs inside the selected sandbox image; Python is only required on the client.

## Where this runs in Flame Cluster

[Flame Cluster](https://github.com/xflops/flame-cluster) brings together the operator, host worker service, management API, and browser console around the Flame runtime. The FFmpeg client submits work to Flame's Session Manager; the console observes that same runtime through the management API.

![Overall Flame Cluster architecture and the FFmpeg task and media paths]({{ '/assets/images/ffmpeg/cluster-architecture.svg' | relative_url }})

*Conceptual architecture for this deployment. The control plane runs in Kubernetes, while the two Linux workers run host services and FFmpeg sandboxes. Solid arrows show task, media, and API paths; dashed arrows show reconciliation. The worker panel represents the services on participating hosts.*

| Component | Role in this example |
| --- | --- |
| Flame operator and CRDs | Reconcile `FlameCluster` and `FlameWorker` configuration, including Session Manager deployment, storage, Services, certificates, and gateway routes. |
| Flame UI and `flame-cluster` API | Show the selected Flame's sessions, tasks, executors, and volumes; read worker inventory from Kubernetes and runtime state from the selected Session Manager. |
| Envoy gateway | Expose the client-facing session and cache TLS endpoints. Shell submissions and media transfers use separate service paths. |
| Flame Session Manager | Own application/session/task state and schedule queued work onto available executors. |
| `flmlet` and Executor Manager | Reconcile worker host services, then launch and bind executors to session work. `flmlet` handles service lifecycle; the Executor Manager handles execution. |
| `flmbox` and `runsc` | Execute the submitted shell commands inside the selected FFmpeg sandbox image. |
| Object cache and CSI services | Serve volume file transfers and mount the same NFS volume for participating caches and executors. The volume controller provisions storage; worker Node services mount it. |

For this run, the Python client first uploaded the MP4 through the cache's Volume API. It then opened one session through the Session Manager and submitted shell tasks. Worker executors mounted the volume at `/media`, read the original video, and wrote their own segment files. A final task merged those files; the client retrieved the preview and metadata through the Volume API.

The operator and `flmlet` maintain the cluster and worker services; FFmpeg tasks are dispatched by Flame through the session. The browser UI reads those same session and task records, which is why the screenshots below can connect a Python submission to task states and durations without a separate progress-tracking service in the example.

## One session, shared media

The pipeline has three execution stages:

| Stage | Tasks | Work |
| --- | --- | --- |
| Probe | One | Read the input video's duration with `ffprobe`. |
| Encode | One per segment | Seek into the original, resize to width 640, and encode video without audio. |
| Merge | One | Concatenate video in timeline order, encode original audio once, and write output metadata. |

All executors in the session mount the same volume at `/media`. The input stays at `/media/input.mp4`; each segment writes a distinct `part-0000.mp4`, `part-0001.mp4`, and so on. There is no separate preprocessing pass that splits and uploads several input files. Each encoder seeks into the shared original using FFmpeg's `-ss` option.

The client opens the session with the image and volume mount:

```python
from flamepy import VolumeMount
from flamepy.agent import open_session

with open_session(
    image="jrottenberg/ffmpeg:7.1-alpine320",
    volumes={volume.name: VolumeMount(mount_path="/media")},
) as session:
    process_video(session, segments=4, timeout=300)
```

One session can supply work to several executors. The example does not choose a worker count or create a session per segment. Flame assigns tasks according to available capacity and cluster and application limits. Four submitted segments therefore provide up to four independent encoding tasks; the segment count alone does not establish how many workers ran concurrently.

## Submit together, merge in order

The important client-side detail is submitting the whole batch before collecting any results. The example maps futures to segment indexes and uses `as_completed()` to collect whichever finishes next:

```python
futures = {
    session.submit_code(
        segment_command(index, duration * index / segments, duration / segments),
        language="shell",
        timeout=timeout,
    ): index
    for index in range(segments)
}
for future in as_completed(futures, timeout=timeout):
    index = futures[future]
    checked(future.result(), f"Segment {index + 1}")
```

Each command uses `libx264`, preset `fast`, CRF 28, `yuv420p`, and one FFmpeg encoding thread. The scale filter `scale=640:-2` preserves aspect ratio while choosing an even height. Segment video has no audio track.

After every segment succeeds, the merge task writes a concat manifest in segment-index order. Completion order never determines playback order. FFmpeg copies the encoded video streams with `-c:v copy` and maps optional audio from the original with `-map '1:a:0?' -c:a aac`. Encoding audio once avoids accumulating separate AAC padding at each segment boundary. Inputs without audio use the same path. The output also uses `+faststart` to move MP4 metadata ahead of media data for progressive playback.

## Run it on a Flame cluster

The cluster needs the registered `flmbox` application, `runsc` on eligible workers, and a configured CSI backend supporting shared read/write mounts. This example uses NFS. Both executor managers and object caches need the corresponding CSI Node service; the Session Manager needs the controller and provisioning parameters. See the [example prerequisites](https://github.com/xflops/flame/tree/main/examples/ffmpeg#1-prepare-the-cluster-and-client) for the configuration.

Volume file transfers require a direct `grpc://`, `grpcs://`, or `grpc+tls://` cache endpoint serving the Volume API. A `grpcs-proxy://` object-reference endpoint cannot be used for these transfers. Configure the client with the appropriate cluster and cache endpoints and TLS credentials.

Create a fresh volume using a recent `flmctl` with volume support:

```shell
flmctl create --volume ffmpeg-demo --capacity 1GiB
flmctl view --volume ffmpeg-demo
```

Creation is asynchronous. The Python client waits for the volume to become `Ready` before uploading. The cluster supplies the configured storage driver and its provisioning parameters; use `--driver ALIAS` at creation if you need to select among configured drivers.

For a reproducible sample with audio, generate a 12-second test clip locally:

```shell
ffmpeg -f lavfi -i testsrc2=size=1280x720:rate=24 \
  -f lavfi -i sine=frequency=440:sample_rate=48000 \
  -t 12 -c:v libx264 -pix_fmt yuv420p -c:a aac input.mp4
```

Then run from a Flame checkout with Python 3.12+ and `uv`:

```shell
cd examples/ffmpeg
uv run main.py /path/to/input.mp4 \
  --volume ffmpeg-demo --segments 4 --output preview.mp4
```

Local FFmpeg is only needed to generate or inspect the sample. The actual encoding tasks use FFmpeg in the sandbox image. Workers must be able to pull that image or have it cached. The default image targets Linux AMD64; `--image` accepts another compatible image, including a digest-pinned reference.

Use a new volume and new local output paths for each run: the example refuses to overwrite an existing uploaded input or local output. `--timeout` applies separately to volume provisioning, probing, the entire segment batch, and merging. More segments expose more independent work, but very short ranges may contain no video frames. Image startup, shared-storage reads, and the final merge also contribute to overall duration.

## A run on the current cluster

We exercised the example on December 18, 2026, using the existing two-worker Linux AMD64 Flame cluster. The dedicated NFS volume was `ffmpeg-blog-20261218`, and the processing session was `flmbox-jFD7Ne`. Each executor requested one CPU and 2 GiB of memory. The image was the example's default `jrottenberg/ffmpeg:7.1-alpine320`.

The client connection used Tailscale. Uploading the 4.26 MB input was slow, and an earlier upload committed without the client receiving its completion response. Before resuming, we checked the input on the worker's mounted volume: its SHA-256 matched the local input exactly. We then used the example's unchanged `process_video()` function in a new Agent session. This is a resumed processing measurement, rather than a successful uninterrupted run of the CLI from a fresh upload.

![FFmpeg session in the flm-cluster session list]({{ '/assets/images/ffmpeg/sessions.png' | relative_url }})

*The real flm-cluster UI showing the FFmpeg session alongside the cluster's existing sessions.*

![FFmpeg session progress and task durations in flm-cluster]({{ '/assets/images/ffmpeg/session-progress.png' | relative_url }})

*An intermediate session snapshot: the probe and three segments have succeeded, while the fourth segment is pending. The session drawer also exposes its resource requests and task events.*

The probe, four segments and merge completed successfully. Client-observed time inside `process_video()` was **68.558 seconds**, including task submission, waiting and result delivery. Opening the Agent session took a further 0.337 seconds. The processing timer excludes volume provisioning, upload, session opening, session closure and output downloads. Downloading the preview and JSON report took 59.463 and 3.661 seconds respectively; the resumed client run took 135.343 seconds in total. The [saved cluster measurements]({{ '/assets/data/ffmpeg-20261218/cluster-results.json' | relative_url }}) include the final session summary and the last captured task response.

The saved UI task responses recorded these creation-to-completion durations:

| Task | Operation | UI duration |
| --- | --- | --- |
| 1 | Probe | 2.713 s |
| 2 | Segment 1 | 1.909 s |
| 3 | Segment 2 | 3.557 s |
| 4 | Segment 3 | 2.990 s |
| 5 | Segment 4 | 62.792 s |

These durations include queueing, executor binding, execution and reporting. They are not isolated FFmpeg encoding times. The fourth segment accounts for most of the processing interval. The last saved task response still showed the merge running; the client subsequently confirmed its success, and the final session summary recorded six successes and zero failures. The closed-session task endpoint returned an upstream error when we attempted a final detailed capture, so the task screenshot above is explicitly an intermediate view.

The downloaded result contains 288 video frames at 640×360, AAC audio, and a reported duration of 12.000 seconds. FFmpeg decoded the complete output without errors.

<video controls preload="metadata" style="width: 100%; max-width: 640px;">
  <source src="{{ '/assets/data/ffmpeg-20261218/preview.mp4' | relative_url }}" type="video/mp4">
</video>

[Download the cluster output]({{ '/assets/data/ffmpeg-20261218/preview.mp4' | relative_url }}) and [its ffprobe report]({{ '/assets/data/ffmpeg-20261218/preview.json' | relative_url }}).

## Outputs and lifecycle

The session closes after processing, and the client downloads `preview.mp4` and `preview.json`. The volume retains the input, individual segments, concat manifest, output and report for inspection. Task completion and session closure do not delete the media.

After inspecting the output and allowing executor references to finish cleanup, request volume deletion explicitly:

```shell
flmctl delete --volume ffmpeg-demo
```

Deletion is asynchronous, and the backend's configured `onDelete` policy controls whether the underlying files are retained or removed. If processing fails, inspect the task and volume events before cleanup; close any interrupted session before deleting its volume.

The [implementation and tests](https://github.com/xflops/flame/tree/main/examples/ffmpeg) show the complete pattern: media bytes live in shared storage, task inputs are shell scripts, and a single session coordinates independent encodes followed by an ordered merge.
