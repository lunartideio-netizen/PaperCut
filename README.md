# PaperCut（纸剪）

> 进剪映之前，像改纸质手稿一样粗剪口播与精修字幕。

专为 **macOS 26.0+（Apple Silicon）** 打造的纯原生离线口播粗剪工作台：支持三档本地离线语音引擎（`SenseVoice 极速口播版` / `Whisper Large-v3-Turbo` / `macOS 原生 SpeechTranscriber`）、NG 重说句与口癖语气词自动预标删、毫秒级去气口滑块、工程自动保存秒恢复、02 号出版物配色界面（亚麻白 + 焦炭褐 + 红枫橘），以及 **0 秒无损一键直达剪映多轨草稿**（或 `VideoToolbox` 硬件编码另存粗剪 MP4 + 对齐 `.srt`）。

## 运行要求
- **系统**：macOS 26.0 及以上（Apple Silicon M 系列芯片）
- **工具链**：Swift 6.2+（Xcode 或 Command Line Tools 均可，无需安装完整 Xcode）
- **可选增强**：
  - 外置离线高精度语音模型（应用内顶栏支持授权目录下载 `SenseVoice INT8` 与 `Whisper Turbo`，支持存放在外置硬盘零主盘占用）
  - 本机安装 `ffmpeg`（`/opt/homebrew/bin/ffmpeg`，用于非常规封装格式抽音轨与多段快速拼接）

## 一键编译与安装

```bash
git clone https://github.com/lunartideio-netizen/PaperCut.git
cd PaperCut
./script/build_and_run.sh
```

常用参数：
- `./script/build_and_run.sh --install`：Release 优化编译并安装至应用程序目录（若挂载 `/Volumes/Apps` 则自动本体存外置盘并在 `/Applications/PaperCut.app` 建立软链）
- `./script/build_and_run.sh --build-only`：仅编译并生成 `dist/PaperCut.app`
- `./script/build_and_run.sh --verify`：启动并校验进程存活
- `./script/build_and_run.sh --test`：运行全部核心单元与离线语音集成测试

## 常用快捷键
| 快捷键 | 功能 |
| :--- | :--- |
| `⌘O` | 导入口播视频 / 音频 |
| `⌥⌘W` | 返回最近粗剪工程列表首页（自动保存当前进度） |
| `⇧⌘R` | 使用当前选中的语音模型重新转写 |
| `Space` | 播放 / 暂停（默认无缝跳过已删文字与静音段，手稿自动滚屏跟随） |
| `点击文字` / `Shift+点击` | 秒跳对应画面 / 连续框选词汇 |
| `双击文字` / `Return` (`↩`) | 原地改字或将选中的多个连续词合并修改 |
| `⌥Return` (`⌥↩`) | 在选中词尾插入 / 取消强制字幕断句符 `↵` |
| `Delete` (`⌫`) | 软删除 / 恢复选中的词汇 |
| `⌘F` | 打开全局查找替换（留空即批量软删口癖） |
| `W` | 展开 / 收起底部通栏音频波形与切点精修轴 |
| `⌘Z` / `⇧⌘Z` | 撤销 / 重做 |
| `⌘E` / `⇧⌘E` | 一键无损导入剪映草稿 / 选择目录另存粗剪 MP4 + 对齐 `.srt` |

## 存储与防爆盘设计
- **零常驻缓存**：临时抽取的 16kHz 音频仅存于系统临时会话目录，切换素材或退出 App 自动彻底删除。
- **安全导出**：默认输出在原视频同目录下并自动追加 `_roughcut` 后缀，绝不覆盖原片。
