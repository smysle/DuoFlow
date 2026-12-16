import AVFoundation
import XCTest
@testable import DuoFlow

@MainActor
final class DownloadRecoveryTests: XCTestCase {
    private func job(_ id: String, port: Int, status: String = "completed") -> DownloadItem {
        DownloadItem(jobId: id, source: .hongguo, title: "同名剧集", subtitle: "", author: "",
                     status: status, fileUrl: "http://127.0.0.1:\(port)/api/v1/downloads/\(id)/hls/master.m3u8?token=new",
                     error: "", bytesDone: 8, bytesTotal: 8, progress: 1)
    }

    func testRetryAfterResumeUsesMatchingJobAndFreshEndpoint() async throws {
        var endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8123")
        var attempts = 0
        let url = try await DownloadRecovery.playbackURL(jobID: "target", endpoint: { endpoint }, retryDelays: [.zero, .zero]) {
            attempts += 1
            switch attempts {
            case 1: throw URLError(.cannotConnectToHost)
            case 2:
                endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8124")
                return [self.job("target", port: 8123)]
            default:
                return [self.job("other", port: 8124), self.job("target", port: 8124)]
            }
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(url.absoluteString, job("target", port: 8124).fileUrl)
    }

    func testExhaustedRetriesNeverUseAnotherJobOrStaleAddress() async {
        let endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8124")
        var attempts = 0
        do {
            _ = try await DownloadRecovery.playbackURL(jobID: "target", endpoint: { endpoint }, retryDelays: [.zero, .zero]) {
                attempts += 1
                switch attempts {
                case 1: return [self.job("other", port: 8124)]
                case 2: return [self.job("target", port: 8124, status: "downloading")]
                default: return [self.job("target", port: 8123)]
                }
            }
            XCTFail("重试耗尽后应提示失败")
        } catch {
            XCTAssertEqual(error as? CoreClientError, .invalidResponse)
            XCTAssertEqual(attempts, 3)
        }
    }

    func testCancelledLookupDoesNotInstallLateResult() async {
        let endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8124")
        let item = job("target", port: 8124)
        let lookup = Task {
            try await DownloadRecovery.playbackURL(jobID: item.id, endpoint: { endpoint }) {
                withUnsafeCurrentTask { $0?.cancel() }
                return [item]
            }
        }
        do {
            _ = try await lookup.value
            XCTFail("取消后的响应不能用于播放")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testPauseAndBufferingPreserveIntentAndLastValidPosition() {
        var recovery = DownloadRecovery()
        let position = CMTime(seconds: 73.25, preferredTimescale: 600)
        recovery.remember(time: position, status: .paused)
        XCTAssertEqual(recovery.position, position)
        XCTAssertFalse(recovery.wantsPlayback)
        recovery.remember(time: .invalid, status: .waitingToPlayAtSpecifiedRate)
        XCTAssertEqual(recovery.position, position)
        XCTAssertTrue(recovery.wantsPlayback)
        // 其他播放器接管音频后，后台快照只能更新进度。
        recovery.wantsPlayback = false
        recovery.remember(time: .zero)
        XCTAssertEqual(recovery.position, position)
        XCTAssertFalse(recovery.wantsPlayback)
        recovery.remember(time: .zero, status: .playing)
        XCTAssertEqual(recovery.position, .zero)
        XCTAssertTrue(recovery.wantsPlayback)
    }
}
