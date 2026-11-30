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

## CPU multimodal runtime (0.4.1)
- llama.cpp b11960 (MIT), official Apple XCFramework verified against release SHA-256: https://github.com/ggml-org/llama.cpp/releases/tag/b11960 .
- Qwen3-VL-2B-Instruct GGUF (Apache-2.0), official Qwen release, weights downloaded separately and SHA-256 checked: https://huggingface.co/Qwen/Qwen3-VL-2B-Instruct-GGUF .
- WhisperKit runs without Metal compute units. The earlier MLX dependency is no longer compiled in this experimental build.

## Ukrainian TTS stress dictionary
- lang-uk/ukrainian-word-stress, MIT license, revision 541d33edf89042913006c50968f91fd48a2b71db. Dictionary converted at build time to read-only SQLite, ambiguous and multi-stress entries omitted. Upstream LICENSE bundled in the app. https://github.com/lang-uk/ukrainian-word-stress
