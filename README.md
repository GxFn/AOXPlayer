# AOXPlayer

基于 AVFoundation 的 iOS 播放基础包，集中管理播放器生命周期、DASH 音视频组合、进度、缓存和播放源预取。

## 主要能力

- `VideoPlayerView` / `VideoPlayerManager`：唯一播放器视图和跨页面所有权迁移
- `DASHCompositionBuilder`：把独立视频轨和音频轨组合成同一 `AVMutableComposition`
- `LiveStreamPlayerView`：集中管理直播候选、首帧门、换源、超时和 AVAudioSession
- `VideoURLPreloader`：按完整播放身份缓存、TTL/LRU 淘汰和在途请求去重
- `VideoCacheManager` / `VideoResourceLoader`：范围请求、磁盘缓存和资源加载
- `PlaybackProgressManager`：按视频身份保存与恢复进度

业务页面应把解析得到的 `audioURL` 与视频分段一起传入；直播页面只映射 `LiveStreamCandidate` 并响应候选耗尽回调，不要在 Feature 内自行创建第二个 AVPlayer 或复制 KVO/超时状态机。

## 工作区接入

AOXPlayer 与 AOXFoundationKit 在 BiliDili 中作为相邻 submodule 使用：

```bash
git clone --recursive https://github.com/GxFn/BiliDili.git
```

独立开发 AOXPlayer 时，也需要把 `AOXFoundationKit` clone 到与本仓库相邻的目录，以满足 `../AOXFoundationKit` 本地依赖。

## 要求与验证

- Swift 6
- iOS 16+

```bash
xcodebuild \
  -scheme AOXPlayer \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro,OS=latest' \
  -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO \
  test
```

仓库提交远端依赖的 `Package.resolved`；本地路径依赖 AOXFoundationKit 则由 CI 固定到显式 commit，二者都需在依赖升级时人工更新并回归。

## License

MIT
