import Foundation
import Speech

/// 用户可执行的一键恢复动作类型
public enum RecoveryActionKind: Sendable, Equatable {
    case downloadModel
    case retryTranscription
    case retryExport
    case retryJianyingImport
    case chooseJianyingDraftRoot
    case openLanguageSettings
    case chooseAnotherFile
    case relinkSavedProject(id: String)
    case none

    public var buttonTitle: String? {
        switch self {
        case .downloadModel: return "下载离线语音包"
        case .retryTranscription: return "重新转写"
        case .retryExport: return "重试另存导出"
        case .retryJianyingImport: return "重试导入剪映"
        case .chooseJianyingDraftRoot: return "手动指定剪映草稿目录"
        case .openLanguageSettings: return "打开系统语言设置"
        case .chooseAnotherFile: return "重新选择素材"
        case .relinkSavedProject: return "重新定位原素材"
        case .none: return nil
        }
    }
}

/// 错误发生的业务环节
public enum ErrorContext: Sendable, Equatable {
    case modelCheck
    case modelDownload
    case mediaImport
    case transcription
    case export
}

/// 面向创作者的人话错误模型（禁止向界面直接抛裸 Swift / NSError）
public struct PaperCutUserError: Error, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let title: String
    public let message: String
    public let actionKind: RecoveryActionKind
    public let technicalDetail: String?

    public init(
        id: UUID = UUID(),
        title: String,
        message: String,
        actionKind: RecoveryActionKind = .none,
        technicalDetail: String? = nil
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.actionKind = actionKind
        self.technicalDetail = technicalDetail
    }
}

/// 内部领域错误（在进入 UI 前统一转为 PaperCutUserError）
public enum PaperCutDomainError: Error, Sendable, Equatable {
    case speechTranscriberUnavailable
    case unsupportedChineseLocale
    case modelNotInstalled
    case cannotImportDirectory
    case unsupportedFileType(String)
    case exportInProgressCannotSwitch
    case noAudioTrack
    case emptyOrCorruptedMedia
    case emptyTranscriptionResult
    case nothingLeftToExport
    case exportFailed(reason: String)
    case jianyingDraftRootNotFound
    case jianyingAppNotFound
    case jianyingImportFailed(reason: String)
    case externalModelNotInstalled(SpeechEngineKind)
    case externalModelInferenceFailed(reason: String)
    case savedProjectMediaMissing(path: String)
}

/// 将底层系统错误统一翻译为清晰可操作的人话提示
public enum ErrorHumanizer {
    public static func map(_ error: any Error, context: ErrorContext) -> PaperCutUserError {
        if let already = error as? PaperCutUserError {
            return already
        }

        if let domainError = error as? PaperCutDomainError {
            return mapDomainError(domainError, context: context)
        }

        let nsError = error as NSError
        let rawDetail = "\(nsError.domain) (\(nsError.code)): \(nsError.localizedDescription)"

        // 1. 磁盘空间不足与目录只读/无权限
        if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC)) {
            return PaperCutUserError(
                title: "磁盘剩余空间不足",
                message: "主硬盘剩余空间不足以写入临时音轨或导出文件，请清理至少 1 GB 空间（或将导出目录改到外置硬盘）后重试。",
                actionKind: context == .export ? .retryExport : (context == .modelDownload ? .downloadModel : .none),
                technicalDetail: rawDetail
            )
        }

        if (nsError.domain == NSCocoaErrorDomain && (nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileWriteVolumeReadOnlyError))
            || (nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EACCES) || nsError.code == Int(EROFS))) {
            return PaperCutUserError(
                title: "导出目录没有写入权限",
                message: "目标文件夹处于只读状态或无写入权限，请重新点击「另存视频+SRT…」选择可写的导出文件夹后重试。",
                actionKind: .retryExport,
                technicalDetail: rawDetail
            )
        }

        // 2. 网络断连 / 超时（下载离线语音模型通用文案）
        if nsError.domain == NSURLErrorDomain {
            return PaperCutUserError(
                title: "离线语音模型下载失败",
                message: "连接模型下载服务器超时或网络已断开，请检查网络连接或代理设置后点击重试。",
                actionKind: .downloadModel,
                technicalDetail: rawDetail
            )
        }

        // 3. 用户主动取消
        if error is CancellationError || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) {
            return PaperCutUserError(
                title: "操作已取消",
                message: "当前任务已手动中止，你可以随时重新发起。",
                actionKind: .none,
                technicalDetail: nil
            )
        }

        // 4. macOS 26 Speech 框架错误码精细映射
        if let speechError = error as? SFSpeechError {
            switch speechError.code {
            case .noModel, .assetLocaleNotAllocated:
                return PaperCutUserError(
                    title: "尚未安装中文离线语音模型",
                    message: "本机还没有下载 macOS 官方中文离线语音包（不占用 App 体积，仅首次下载一次即可永久离线转写）。",
                    actionKind: .downloadModel,
                    technicalDetail: rawDetail
                )
            case .cannotAllocateUnsupportedLocale:
                return PaperCutUserError(
                    title: "当前系统暂不支持中文离线语音包",
                    message: "未能在 macOS 语音库中匹配到简体中文（zh_CN）模型，请前往「系统设置 → 通用 → 语言与地区」确认已添加中文。",
                    actionKind: .openLanguageSettings,
                    technicalDetail: rawDetail
                )
            case .tooManyAssetLocalesAllocated:
                return PaperCutUserError(
                    title: "离线语音槽位已满",
                    message: "系统保留的离线语音语言数量已达上限，PaperCut 将尝试自动释放闲置语言槽位，请点击重试。",
                    actionKind: context == .modelDownload ? .downloadModel : .retryTranscription,
                    technicalDetail: rawDetail
                )
            case .insufficientResources:
                return PaperCutUserError(
                    title: "系统内存或算力资源紧张",
                    message: "当前 Mac 可用内存不足以启动本地语音推理，建议先关闭剪映或其他高占用应用后再试。",
                    actionKind: .retryTranscription,
                    technicalDetail: rawDetail
                )
            case .unexpectedAudioFormat, .incompatibleAudioFormats:
                return PaperCutUserError(
                    title: "音频采样格式不兼容",
                    message: "该素材的音轨编码比较特殊，请点击重试或换用标准 MP4 / MOV / WAV / M4A 文件。",
                    actionKind: .chooseAnotherFile,
                    technicalDetail: rawDetail
                )
            default:
                break
            }
        }

        // 5. 兜底按上下文给出明确人话说明
        switch context {
        case .modelCheck, .modelDownload:
            return PaperCutUserError(
                title: "离线语音模型准备失败",
                message: "无法获取或安装当前选中的本地离线语音模型，请检查网络与外置目录权限后重试。",
                actionKind: .downloadModel,
                technicalDetail: rawDetail
            )
        case .mediaImport:
            return PaperCutUserError(
                title: "无法读取该音视频文件",
                message: "文件可能已损坏、受编码限制或路径已失效，请换一个标准 MP4 / MOV / M4A / WAV 素材试试。",
                actionKind: .chooseAnotherFile,
                technicalDetail: rawDetail
            )
        case .transcription:
            return PaperCutUserError(
                title: "本地语音转写中断",
                message: "转写过程中遇到异常，请确认当前语音模型及外置硬盘已就绪后重试，或在设置 (⌘,) 切换其他引擎。",
                actionKind: .retryTranscription,
                technicalDetail: rawDetail
            )
        case .export:
            return PaperCutUserError(
                title: "粗剪视频导出失败",
                message: "硬件编码导出未完成，请确认目标文件夹有写入权限且磁盘空间充足后重试。",
                actionKind: .retryExport,
                technicalDetail: rawDetail
            )
        }
    }

    private static func mapDomainError(_ error: PaperCutDomainError, context: ErrorContext) -> PaperCutUserError {
        switch error {
        case .speechTranscriberUnavailable:
            return PaperCutUserError(
                title: "当前设备不支持本地语音引擎",
                message: "PaperCut 需要运行在 macOS 26.0 及以上的 Apple Silicon Mac 上才能启用原生离线转写。",
                actionKind: .none
            )
        case .unsupportedChineseLocale:
            return PaperCutUserError(
                title: "未找到简体中文离线语音支持",
                message: "系统语音引擎未返回中文（zh-CN）支持列表，请在系统设置中检查语言与听写设置。",
                actionKind: .openLanguageSettings
            )
        case .modelNotInstalled:
            return PaperCutUserError(
                title: "需要先下载中文离线语音包",
                message: "检测到本机尚未安装苹果中文离线语音模型，点击右侧按钮即可一键下载（下载后全程断网可用）。",
                actionKind: .downloadModel
            )
        case .cannotImportDirectory:
            return PaperCutUserError(
                title: "不支持直接拖入文件夹",
                message: "请拖入单个口播视频或音频文件（支持 MP4 / MOV / MKV / M4A / WAV / MP3）。",
                actionKind: .chooseAnotherFile
            )
        case .unsupportedFileType(let ext):
            let label = ext.isEmpty ? "无后缀文件" : ".\(ext) 文件"
            return PaperCutUserError(
                title: "不支持的素材格式（\(label)）",
                message: "PaperCut 仅支持音视频文件（如 MP4、MOV、M4A、WAV、MP3），不支持图片或文档。",
                actionKind: .chooseAnotherFile
            )
        case .exportInProgressCannotSwitch:
            return PaperCutUserError(
                title: "正在导出粗剪成片，暂时无法换片",
                message: "请等待当前导出完成，或先点击「取消导出」后再导入新素材。",
                actionKind: .none
            )
        case .noAudioTrack:
            return PaperCutUserError(
                title: "该视频没有音频轨道",
                message: "未在导入的文件里检测到人声音轨，请确认原视频录制了声音。",
                actionKind: .chooseAnotherFile
            )
        case .emptyOrCorruptedMedia:
            return PaperCutUserError(
                title: "素材时长为空或文件已损坏",
                message: "无法解析出有效的媒体时长，请检查文件是否完整。",
                actionKind: .chooseAnotherFile
            )
        case .emptyTranscriptionResult:
            return PaperCutUserError(
                title: "未识别到清晰人声内容",
                message: "整段音频几乎为静音或环境噪音，未能识别出可编辑的文字，但你仍可展开底部波形轴查看气口分布。",
                actionKind: .chooseAnotherFile
            )
        case .nothingLeftToExport:
            return PaperCutUserError(
                title: "全部内容均已被删除",
                message: "当前保留时长为 0 秒，请至少保留一段文字或调低静音切除范围后再导出。",
                actionKind: .none
            )
        case .exportFailed(let reason):
            return PaperCutUserError(
                title: "另存粗剪文件失败",
                message: "视频编码器未能完成拼接导出，请检查磁盘剩余空间或目标文件夹权限后重试。",
                actionKind: .retryExport,
                technicalDetail: reason
            )
        case .jianyingDraftRootNotFound:
            return PaperCutUserError(
                title: "未找到剪映本地草稿库目录",
                message: "未能在默认路径或剪映设置中定位到草稿文件夹（com.lveditor.draft）。请先启动一次剪映专业版，或手动指定剪映草稿保存目录。",
                actionKind: .chooseJianyingDraftRoot
            )
        case .jianyingAppNotFound:
            return PaperCutUserError(
                title: "草稿已写入，但未找到剪映客户端",
                message: "无损粗剪草稿已成功写入剪映草稿库，但未在 /Volumes/Apps 或 /Applications 中检测到剪映专业版，请手动打开剪映查看。",
                actionKind: .none
            )
        case .jianyingImportFailed(let reason):
            return PaperCutUserError(
                title: "导入剪映草稿库失败",
                message: "写入剪映草稿文件时遇到异常，请确认剪映草稿目录可写且磁盘空间充足后重试。",
                actionKind: .retryJianyingImport,
                technicalDetail: reason
            )
        case .externalModelNotInstalled(let kind):
            return PaperCutUserError(
                title: "尚未下载「\(kind.toolbarShortName)」离线模型",
                message: "需先选择模型存放文件夹并完成下载（\(kind.approxDownloadSizeDescription)），或临时切回 macOS 原生引擎。",
                actionKind: .downloadModel
            )
        case .externalModelInferenceFailed(let reason):
            return PaperCutUserError(
                title: "本地高精度语音推理失败",
                message: "调用离线语音模型未成功完成，你可以点击重试或临时切换至其他引擎。",
                actionKind: .retryTranscription,
                technicalDetail: reason
            )
        case .savedProjectMediaMissing(let path):
            return PaperCutUserError(
                title: "原视频文件已被移动或所在磁盘未挂载",
                message: "找不到素材路径：\(path)。请挂载对应移动硬盘或重新导入该视频。",
                actionKind: .chooseAnotherFile
            )
        }
    }
}
