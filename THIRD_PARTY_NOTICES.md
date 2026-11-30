# Third-party notices and integration policy

SmartRay's openvision-visor branch adopts GNU AGPL v3 for original SmartRay code under the owner's control. See LICENSE.

## Planned upstream integrations

- Visor iOS: https://github.com/Bayou-Brains/visor-ios — GNU AGPL-3.0; Swift port of https://github.com/macedonga/visor (GNU AGPL-3.0).
- OpenVision: https://github.com/rayl15/OpenVision — preserve upstream copyright and MIT license notices for any imported code; verify per-file and vendored licenses.

This list documents intended integrations, not a claim that upstream source has already been imported. Preserve original notices, identify upstream revisions, and mark modified files with dates. Before distributing an integrated IPA, verify all dependency licenses (including Meta DAT SDK and voice assets), provide the exact corresponding source and build scripts without access restrictions, and include applicable license texts and notices. Do not distribute an incompatible combined work. Never publish credentials or personal data.

## Speech engines

- Supertonic Swift 0.6.1: MIT. ONNX Runtime: MIT. Model weights are separately downloaded by the user under BigScience Open RAIL-M, not bundled or relicensed under AGPL. See https://github.com/onethreeeseven/supertonic.swift/blob/0.6.1/MODEL-LICENSE before downloading. Review compatibility before any future bundled distribution.
- Azure Speech: external Microsoft service; user supplies own subscription key and region. Text sent to Microsoft when Azure synthesis is selected. Use F0 for the free tier.

## Local AI
- On-device MLX architecture adapted from OpenVision (MIT), https://github.com/rayl15/OpenVision/tree/b1e2350d0b37b7ca273f6e3c505dec254bd78370. MLX / mlx-swift-lm (MIT), Hugging Face Swift (Apache-2.0), WhisperKit (MIT). Model weights are downloaded separately on the device; model-specific licenses apply. Qwen2.5-3B-Instruct has its own Qwen Research license; SmolVLM2 has Apache-2.0. Review model cards before redistribution. No cloud LLM APIs are used.
