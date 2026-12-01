<img src="docs/logo.svg" width="64" height="64" alt="">

# DepthKey

Webcam background removal by **depth** instead of a green screen or person segmentation:
everything nearer than a cut-off distance stays, the rest is blurred, replaced or keyed out.
Depth comes from Apple's [Depth Pro 2](https://huggingface.co/apple/DepthPro2), which estimates
metric depth per pixel and stays steady from frame to frame.

Because it cuts by distance, it keeps whatever is near you (the mug you hold up, your chair, a
second person), not just a detected person.

DepthKey is a native app for Apple silicon and macOS 15+. Pick the camera, background and
cut-off in its window; it sends the result to the OBS Virtual Camera (OBS 30+ installed), which
Zoom, Meet, Slack, Teams or OBS then use as a normal camera. The model runs on the Mac's GPU
(Core ML) in real time.

<img src="docs/screenshot.png" width="1000" alt="DepthKey in Depth view on a live camera: the person in front in orange, the room behind in blue and green, with the Presets panel at the top of the sidebar">

<sub>Depth view of the camera: red is near, blue is far.</sub>

Download the DMG from [Releases](https://github.com/elalemanyo/depthkey/releases/latest), or build it:

```bash
mac/build.sh run
```

Install, use and build: [`mac/README.md`](mac/README.md).

## License

The code in this repository is under the [MIT License](LICENSE). It is not affiliated with Apple.
The Depth Pro 2 weights are downloaded on first start and are under Apple's license: the
[weights](https://github.com/apple-aiml-research/ml-depth-pro-2/blob/main/LICENSE_MODEL) are for
non-commercial research use only.
