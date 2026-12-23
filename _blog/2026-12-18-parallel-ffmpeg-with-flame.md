---
layout: blog
title: "Parallel FFmpeg Processing with One Flame Agent Session"
date: 2026-12-18
description: "Process a 20 MB Big Buck Bunny MP4 through one Flame Agent session, with shared NFS storage and live cluster UI task results."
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

For a direct connection, configure a `grpc://`, `grpcs://` or `grpc+tls://` cache endpoint serving the Volume API. The recorded run below used a worker's local Volume API for the initial upload.

> **Flame 0.8.0 update.** The direct connection requirement in the example README is outdated for Python `Volume.put_file` and `Volume.get_file`. With the configuration downloaded from the Flame UI, these methods also work through `grpc-proxy://` and `grpcs-proxy://` gateways. For secure connections, both synchronous and asynchronous clients use the configured cache TLS credentials. See the [0.8.0 release notes](https://github.com/xflops/flame/blob/v0.8.0/docs/releases/v0.8.0.md#L25-L28).

Create a fresh volume using a recent `flmctl` with volume support:

```shell
flmctl create --volume ffmpeg-demo --capacity 1GiB
flmctl view --volume ffmpeg-demo
```

Creation is asynchronous. The Python client waits for the volume to become `Ready` before uploading. The cluster supplies the configured storage driver and its provisioning parameters; use `--driver ALIAS` at creation if you need to select among configured drivers.

For a real media sample, download this 10-second, 1920×1080 excerpt from *Big Buck Bunny*. The file is 20,967,026 bytes (about 20 MB):

```shell
curl -L --fail \
  https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/1080/Big_Buck_Bunny_1080_10s_20MB.mp4 \
  -o input.mp4
```

Then run from a Flame checkout with Python 3.12+ and `uv`:

```shell
cd examples/ffmpeg
uv run main.py /path/to/input.mp4 \
  --volume ffmpeg-demo --segments 4 --output preview.mp4
```

The [sample from Test Videos](https://test-videos.co.uk/bigbuckbunny/mp4-h264) contains 600 H.264 frames at 60 fps and has no audio track. The same merge command handles this through its optional audio mapping. *Big Buck Bunny* is © 2008 Blender Foundation / [www.bigbuckbunny.org](https://peach.blender.org/), released under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/); see the project's [license and attribution information](https://peach.blender.org/about/). The output below is an adapted excerpt, resized and re-encoded by this example.

Local FFmpeg is only needed to inspect the sample. The actual encoding tasks use FFmpeg in the sandbox image. Workers must be able to pull that image or have it cached. The default image targets Linux AMD64; `--image` accepts another compatible image, including a digest-pinned reference.

Where registry access requires mirrors, configure both containerd and `flmbox`. Their image clients use separate configuration: containerd's registry hosts files do not configure flmbox's sandbox image pulls. Before the run below, we supplied flmbox with the workers' existing mirrors and verified the FFmpeg image was available on both workers.

Use a new volume and new local output paths for each run: the example refuses to overwrite an existing uploaded input or local output. `--timeout` applies separately to volume provisioning, probing, the entire segment batch, and merging. More segments expose more independent work, but very short ranges may contain no video frames. Image startup, shared-storage reads, and the final merge also contribute to overall duration.

## A run on the current cluster

We ran the 20 MB *Big Buck Bunny* clip on December 19, 2026, using the existing two-worker Linux AMD64 Flame cluster. Previous demo sessions had been removed, so the console shows only this new run. Its dedicated NFS volume was `ffmpeg-bbb-1080p-20261219`, and its session was `flmbox-TWSMPD`. Each executor requested one CPU and 2 GiB of memory. The example's default FFmpeg image was prepared on both workers before processing.

To avoid transferring the full MP4 over the client's Tailscale connection, a worker downloaded the sample and uploaded it through its local Volume API. We verified that its SHA-256 matched the separately downloaded client copy. The Python client then used the example's unchanged `process_video()` function to probe, submit four segment tasks, and merge their outputs.

![The cleaned flm-cluster console with one completed FFmpeg workload]({{ '/assets/images/ffmpeg-bbb-1080p/sessions.png' | relative_url }})

*The session list after cleanup and the new demo: one workload, with all six tasks completed.*

![All six FFmpeg tasks succeeded, with their durations in the live cluster UI]({{ '/assets/images/ffmpeg-bbb-1080p/task-performance.png' | relative_url }})

*The live session drawer showing six successes, zero failures, and every task's duration. We held the session open until this capture completed, then closed it and downloaded the output.*

| Measurement | Observed value |
| --- | --- |
| Input | 20,967,026 bytes; 1920×1080 H.264 |
| Video duration and frame rate | 10 seconds at 60 fps |
| Segment tasks | 4 |
| Successful tasks, including probe and merge | 6 of 6 |
| Probe-to-merge client time | 9.178 s |
| Output | 574,714 bytes; 640×360 H.264 |
| Output frames and duration | 600 frames; 10.000 s |

The probe-to-merge timer includes remote submission, queueing, execution, and result delivery. It excludes volume provisioning, input download/upload, session opening, UI capture, and output downloads. The worker-local Volume API upload took 2.086 seconds; that is a separate measurement from the client-observed processing time.

The UI recorded these per-task creation-to-completion durations:

| Task | Operation | UI duration |
| --- | --- | --- |
| 1 | Probe | 1.384 s |
| 2 | Video segment | 2.647 s |
| 3 | Video segment | 4.645 s |
| 4 | Video segment | 4.637 s |
| 5 | Video segment | 4.305 s |
| 6 | Merge and report | 1.811 s |

These durations include queueing, executor binding, execution and reporting; they are not isolated encoder CPU times. Segment work overlaps, so adding the task durations does not give the pipeline's wall time. The [saved cluster measurements]({{ '/assets/data/ffmpeg-bbb-1080p-20261219/cluster-results.json' | relative_url }}) contain the actual UI task responses and session summaries.

The downloaded video retains all 600 frames and the 10-second duration, with no audio track, matching the source. FFmpeg decoded the complete output without errors.

<video controls preload="metadata" poster="{{ '/assets/images/ffmpeg-bbb-1080p/preview-poster.jpg' | relative_url }}" style="width: 100%; max-width: 640px;">
  <source src="{{ '/assets/data/ffmpeg-bbb-1080p-20261219/preview.mp4' | relative_url }}" type="video/mp4">
</video>

*Adapted excerpt from Big Buck Bunny, © 2008 Blender Foundation / www.bigbuckbunny.org, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). The example resized and re-encoded the source supplied by Test Videos.*

[Download the cluster output]({{ '/assets/data/ffmpeg-bbb-1080p-20261219/preview.mp4' | relative_url }}), [its ffprobe report]({{ '/assets/data/ffmpeg-bbb-1080p-20261219/preview.json' | relative_url }}), and [source provenance]({{ '/assets/data/ffmpeg-bbb-1080p-20261219/source.json' | relative_url }}).

## Outputs and lifecycle

The session closes after processing, and the client downloads `preview.mp4` and `preview.json`. The volume retains the input, individual segments, concat manifest, output and report for inspection. Task completion and session closure do not delete the media.

After inspecting the output and allowing executor references to finish cleanup, request volume deletion explicitly:

```shell
flmctl delete --volume ffmpeg-demo
```

Deletion is asynchronous, and the backend's configured `onDelete` policy controls whether the underlying files are retained or removed. If processing fails, inspect the task and volume events before cleanup; close any interrupted session before deleting its volume.

The [implementation and tests](https://github.com/xflops/flame/tree/main/examples/ffmpeg) show the complete pattern: media bytes live in shared storage, task inputs are shell scripts, and a single session coordinates independent encodes followed by an ordered merge.
