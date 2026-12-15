import Foundation
import CoreBluetooth

/// Stable Chinese messages, independent of the phone's or framework's language.
enum UserFacingError {
  static func message(_ error: Error, fallback: String = "操作失败，请稍后重试") -> String {
    let ns = error as NSError
    if ns.domain == CBErrorDomain {
      switch ns.code {
      case 3, 7: return "蓝牙连接已断开，请将耳机靠近手机后重新连接"
      case 5: return "蓝牙操作已取消"
      case 6, 15: return "蓝牙连接超时，请确认耳机已开机并靠近手机后重试"
      case 10: return "无法连接耳机，请确认设备可连接后重试"
      case 11, 16: return "蓝牙连接数量已达上限，请断开其他设备后重试"
      case 12: return "未找到蓝牙设备，请重新扫描"
      case 13: return "设备不支持此蓝牙操作"
      case 14: return "蓝牙配对信息已失效，请重新连接设备"
      default: return "蓝牙操作失败，请重新连接耳机（错误码 \(ns.code)）"
      }
    }
    if ns.domain == CBATTErrorDomain {
      switch ns.code {
      case 2, 3: return "设备不允许此蓝牙读写操作"
      case 5, 8, 12, 15: return "蓝牙认证未完成，请重新连接设备"
      case 6, 10: return "设备不支持此蓝牙功能"
      case 9, 17: return "设备蓝牙资源不足，请稍后重试"
      default: return "蓝牙数据传输失败，请重新连接（错误码 \(ns.code)）"
      }
    }
    if ns.domain == NSURLErrorDomain {
      switch ns.code {
      case NSURLErrorCancelled: return "网络请求已取消"
      case NSURLErrorTimedOut: return "网络请求超时，请检查网络后重试"
      case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed: return "网络不可用，请检查 Wi-Fi 或蜂窝网络"
      case NSURLErrorNetworkConnectionLost: return "网络连接已中断，请重试"
      case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "无法找到服务器，请检查网络后重试"
      case NSURLErrorCannotConnectToHost: return "无法连接服务器，请稍后重试"
      case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid: return "服务器安全连接失败，请检查日期和网络设置"
      default: return "网络请求失败，请稍后重试（错误码 \(ns.code)）"
      }
    }
    if ns.domain == NSCocoaErrorDomain {
      switch ns.code {
      case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return "文件不存在，请重新选择或下载"
      case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return "无法访问文件，请重新选择文件或保存位置"
      case NSFileWriteOutOfSpaceError: return "手机存储空间不足，请清理后重试"
      default: break
      }
    }
    if let cloud = error as? CloudError {
      switch cloud.code {
      case "INVALID_ACCESS_KEY": return "账号凭证已失效，请使用有效凭证重新登录"
      case "BAD_CREDENTIALS": return "账号或密码错误，请重新输入"
      case "ACCOUNT_TAKEN": return "这个账号已被使用"
      case "ACCOUNT_CHANGED_ONCE": return "账号只能修改一次"
      case "TOO_MANY_REQUESTS": return "尝试次数过多，请稍后再试"
      case "NOT_YOUR_DEVICE": return "这副耳机不属于当前账号，请刷新设备列表"
      default: break
      }
      if !containsChinese(cloud.message) {
        if cloud.status == 401 { return "登录已失效，请重新登录" }
        if cloud.status == 403 { return "当前账号没有此操作权限" }
        if cloud.status >= 500 { return "服务器暂时不可用，请稍后重试" }
      }
    }
    if error is CancellationError { return "操作已取消" }
    let description = (error as? LocalizedError)?.errorDescription ?? ns.localizedDescription
    return containsChinese(description) ? description : fallback
  }
  private static func containsChinese(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
  }
}
extension Error {
  var userMessage: String { UserFacingError.message(self) }
}
