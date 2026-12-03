# install-deepstream-9.2

Installs DeepStream SDK 9.2 on Jetson arm64 with L4T R39.2 (JetPack 7.2.1)
or on x86-64 Ubuntu 24.04 and 26.04 under WSL2.

```sh
./install-deepstream-9.2.sh --install
./install-deepstream-9.2.sh --verify
./install-deepstream-9.2.sh --remove
```

Jetson uses NVIDIA's native arm64 package and the configured Jetson APT
repositories. Removal retains shared dependencies. Ubuntu 26.04 on WSL2
uses an experimental private SDK and runtime.

[NVIDIA DeepStream SDK Developer Guide | DeepStream](https://docs.nvidia.com/deepstream)

[DeepStream Coding Agent | DeepStream](https://docs.nvidia.com/deepstream/text/DS_AI_Agent)

[Inference Builder MCP | DeepStream](https://docs.nvidia.com/deepstream/text/DS_AI_Agent_MCP)
