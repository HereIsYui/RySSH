import Foundation

enum ServerInspection: String, Codable, Sendable {
    case overview, disk, memory, load, uptime

    var title: String {
        switch self {
        case .overview: return "服务器状态"
        case .disk: return "根分区磁盘空间"
        case .memory: return "内存用量"
        case .load: return "系统负载"
        case .uptime: return "开机时长"
        }
    }

    var details: String {
        switch self {
        case .overview: return "读取开机时长、平均负载、内存用量和根分区磁盘空间。"
        case .disk: return "读取根分区的总容量、可用空间和使用率。"
        case .memory: return "读取物理内存的总量和当前使用情况。"
        case .load: return "读取最近 1、5、15 分钟的平均负载。"
        case .uptime: return "读取这台服务器自上次开机以来的运行时间。"
        }
    }

    static func match(_ question: String) -> Self? {
        guard question.utf8.count <= 512 else { return nil }
        var phrase = question.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "　", with: "")
        if let last = phrase.last, "。？！?!".contains(last) { phrase.removeLast() }
        if let last = phrase.last, "呢吗吧".contains(last) { phrase.removeLast() }
        // Match a whole request. Additional tasks, paths and named servers
        // must remain part of the user's question when it goes to the model.
        for choices in [
            ["麻烦你", "麻烦", "请问", "请"],
            ["帮我", "给我", "替我"],
            ["查询一下", "查看一下", "看一下", "查一下", "检查一下", "看看", "查查", "查看", "查询", "检查"],
            ["这台服务器", "当前服务器", "这台主机", "当前主机", "这台机器", "服务器", "主机", "机器"],
            ["现在的", "当前的", "现在", "当前", "的"]
        ] {
            if let prefix = choices.first(where: { phrase.hasPrefix($0) }) {
                phrase.removeFirst(prefix.count)
            }
        }
        switch phrase {
        case "状态", "概况", "运行概况", "运行状态", "运行情况", "整体状态", "健康状况", "系统状态",
             "怎么样", "运行怎么样", "运行得怎么样", "运行得如何", "是否正常", "运行正常":
            return .overview
        case "磁盘", "硬盘空间", "磁盘空间", "磁盘用量", "磁盘使用率", "磁盘使用情况",
             "磁盘还剩多少", "磁盘还剩多少空间", "磁盘还有多少", "磁盘还有多少空间",
             "还剩多少磁盘空间", "根目录空间", "根分区还剩多少空间":
            return .disk
        case "内存", "内存用量", "内存占用", "内存使用情况", "内存状态", "可用内存", "剩余内存",
             "内存用了多少", "内存还剩多少", "内存还有多少", "还有多少内存", "还剩多少内存":
            return .memory
        case "负载", "系统负载", "平均负载", "负载情况", "负载怎么样", "负载是多少", "负载高":
            return .load
        case "开机时长", "运行时间", "在线时长", "开机多久了", "跑了多久", "运行了多久", "运行多久了":
            return .uptime
        default: return nil
        }
    }
}
