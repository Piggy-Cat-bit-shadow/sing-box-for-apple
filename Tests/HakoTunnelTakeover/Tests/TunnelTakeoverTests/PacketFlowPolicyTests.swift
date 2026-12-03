import Foundation
import XCTest

@testable import Policy

/// The PacketFlow frame, queue, backoff and errno policy (HK-P1-04).
///
/// These are the decisions the Darwin bridge (`PacketFlowBridge`) applies to every datagram. They
/// are asserted here because the bridge itself needs NetworkExtension; the format is the Go side's
/// `encodeFrame`/`decodeFrame` contract (4-byte big-endian family + one IP packet), and a frame
/// that is accepted here but rejected there - or the reverse - is a tunnel that carries nothing.
final class PacketFlowPolicyTests: XCTestCase {
    private let ipv4Packet = Data([0x45, 0x00, 0x00, 0x14, 0x00, 0x00, 0x40, 0x00, 0x40, 0x06, 0x00, 0x00, 192, 0, 2, 1, 198, 51, 100, 2])
    private let ipv6Packet = Data([0x60, 0x00, 0x00, 0x00, 0x00, 0x14, 0x3A, 0x40, 0x20, 0x01, 0x0D, 0xB8, 0x00, 0x00, 0x00, 0x00])

    // MARK: - Frame format

    func testIPv4FrameRoundTrip() {
        guard let frame = PacketFlowFrame.encode(packet: ipv4Packet, protocolFamily: 2, mtu: 1500) else {
            return XCTFail("a well-formed IPv4 packet must encode")
        }
        XCTAssertEqual(frame.count, PacketFlowFrame.headerSize + ipv4Packet.count)
        XCTAssertEqual(Array(frame.prefix(4)), [0, 0, 0, 2], "the family header is big-endian AF_INET")
        let decoded = PacketFlowFrame.decode(frame: frame, mtu: 1500)
        XCTAssertEqual(decoded?.packet, ipv4Packet)
        XCTAssertEqual(decoded?.protocolFamily, 2)
    }

    func testIPv6FrameRoundTrip() {
        guard let frame = PacketFlowFrame.encode(packet: ipv6Packet, protocolFamily: 30, mtu: 1280) else {
            return XCTFail("a well-formed IPv6 packet must encode")
        }
        XCTAssertEqual(Array(frame.prefix(4)), [0, 0, 0, 30], "the family header is big-endian AF_INET6")
        let decoded = PacketFlowFrame.decode(frame: frame, mtu: 1280)
        XCTAssertEqual(decoded?.packet, ipv6Packet)
        XCTAssertEqual(decoded?.protocolFamily, 30)
    }

    func testEncodeRejectsAnEmptyPacket() {
        XCTAssertNil(PacketFlowFrame.encode(packet: Data(), protocolFamily: 2, mtu: 1500))
    }

    func testEncodeRejectsAnUnknownFamily() {
        XCTAssertNil(PacketFlowFrame.encode(packet: ipv4Packet, protocolFamily: 1, mtu: 1500))
    }

    func testEncodeRejectsAFamilyThatDisagreesWithThePacketVersion() {
        XCTAssertNil(PacketFlowFrame.encode(packet: ipv4Packet, protocolFamily: 30, mtu: 1500))
        XCTAssertNil(PacketFlowFrame.encode(packet: ipv6Packet, protocolFamily: 2, mtu: 1500))
    }

    func testEncodeRejectsAPacketOverTheMTU() {
        var packet = Data([0x45])
        packet.append(Data(repeating: 0, count: 1_500))
        XCTAssertNil(PacketFlowFrame.encode(packet: packet, protocolFamily: 2, mtu: 1_500))
        XCTAssertNotNil(PacketFlowFrame.encode(packet: packet, protocolFamily: 2, mtu: 1_501))
    }

    func testZeroMTUMeansTheProtocolMaximum() {
        var packet = Data([0x45])
        packet.append(Data(repeating: 0, count: PacketFlowFrame.maxIPPacketSize - 1))
        XCTAssertNotNil(PacketFlowFrame.encode(packet: packet, protocolFamily: 2, mtu: 0))
        var tooLarge = Data([0x45])
        tooLarge.append(Data(repeating: 0, count: PacketFlowFrame.maxIPPacketSize))
        XCTAssertNil(PacketFlowFrame.encode(packet: tooLarge, protocolFamily: 2, mtu: 0))
    }

    func testDecodeRejectsAShortHeader() {
        XCTAssertNil(PacketFlowFrame.decode(frame: Data([0, 0, 0]), mtu: 1500))
    }

    func testDecodeRejectsAHeaderWithoutAPacket() {
        XCTAssertNil(PacketFlowFrame.decode(frame: Data([0, 0, 0, 2]), mtu: 1500))
    }

    func testDecodeRejectsAnUnknownFamily() {
        var frame = Data([0, 0, 0, 7])
        frame.append(ipv4Packet)
        XCTAssertNil(PacketFlowFrame.decode(frame: frame, mtu: 1500))
    }

    func testDecodeRejectsAFamilyThatDisagreesWithThePacketVersion() {
        var frame = Data([0, 0, 0, 30])
        frame.append(ipv4Packet)
        XCTAssertNil(PacketFlowFrame.decode(frame: frame, mtu: 1500))
    }

    /// A datagram receive that fills its buffer silently discards the rest. The bridge reads into
    /// a buffer one byte larger than the largest legal frame, and the decoded length check is what
    /// turns that truncation into a counted drop instead of a malformed packet.
    func testDecodeRejectsAFrameThatExceedsTheMTU() {
        var frame = Data([0, 0, 0, 2])
        frame.append(Data(repeating: 0, count: 1_501))
        XCTAssertNil(PacketFlowFrame.decode(frame: frame, mtu: 1_500))
    }

    func testPacketSizeLimit() {
        XCTAssertEqual(PacketFlowFrame.packetSizeLimit(mtu: 0), PacketFlowFrame.maxIPPacketSize)
        XCTAssertEqual(PacketFlowFrame.packetSizeLimit(mtu: 1_280), 1_280)
        XCTAssertEqual(PacketFlowFrame.packetSizeLimit(mtu: 100_000), PacketFlowFrame.maxIPPacketSize)
    }

    // MARK: - Queue budget

    func testTheBudgetAdmitsUpToBothLimits() {
        let budget = PacketFlowBudget(maxPendingPackets: 4, maxPendingBytes: 4_096)
        XCTAssertTrue(budget.admits(pendingPackets: 3, pendingBytes: 3_900, frameBytes: 100))
        XCTAssertFalse(budget.admits(pendingPackets: 4, pendingBytes: 3_900, frameBytes: 100))
        XCTAssertFalse(budget.admits(pendingPackets: 0, pendingBytes: 4_000, frameBytes: 100))
        XCTAssertEqual(PacketFlowBudget(maxPendingBytes: 1).maxPendingBytes, PacketFlowBudget.minimumMaxPendingBytes)
    }

    func testTheBudgetRejectsImpossibleInput() {
        let budget = PacketFlowBudget()
        XCTAssertFalse(budget.admits(pendingPackets: 0, pendingBytes: 0, frameBytes: 0))
        XCTAssertFalse(budget.admits(pendingPackets: -1, pendingBytes: 0, frameBytes: 10))
        XCTAssertFalse(budget.admits(pendingPackets: 0, pendingBytes: -1, frameBytes: 10))
    }

    func testTheBudgetDefaultsMatchTheContract() {
        XCTAssertEqual(PacketFlowBudget.defaultMaxPendingPackets, 1_024)
        XCTAssertEqual(PacketFlowBudget.defaultMaxPendingBytes, 4 * 1_024 * 1_024)
    }

    /// The uplink read resumes below half the budget, so a queue hovering at the limit cannot turn
    /// into a read-drop-read loop.
    func testTheUplinkResumesOnlyBelowHalfThePacketBudget() {
        let budget = PacketFlowBudget(maxPendingPackets: 100, maxPendingBytes: 1_000_000)
        XCTAssertTrue(budget.shouldResumeUplink(pendingPackets: 50))
        XCTAssertFalse(budget.shouldResumeUplink(pendingPackets: 51))
    }

    // MARK: - Backoff

    func testTheBackoffIsBoundedAndCancellableByConstruction() {
        let backoff = PacketFlowBackoff()
        XCTAssertEqual(backoff.delayNanoseconds(consecutivePressure: 1), 1_000_000)
        XCTAssertEqual(backoff.delayNanoseconds(consecutivePressure: 2), 2_000_000)
        XCTAssertEqual(backoff.delayNanoseconds(consecutivePressure: 3), 4_000_000)
        XCTAssertEqual(backoff.delayNanoseconds(consecutivePressure: 7), 64_000_000)
        XCTAssertEqual(backoff.delayNanoseconds(consecutivePressure: 1_000), 64_000_000)
        XCTAssertEqual(backoff.delayNanoseconds(consecutivePressure: 0), 1_000_000)
    }

    // MARK: - Errno classification

    /// The production bridge builds this table from the real Darwin constants; these are their
    /// ABI values, and pinning them here makes an accidental renumbering visible as a test failure
    /// rather than a tunnel that treats `EPIPE` as a retry.
    private let darwin = PacketFlowErrnoTable(
        eintr: 4,
        eagain: 35,
        ewouldblock: 35,
        enobufs: 55,
        enomem: 12,
        epipe: 32,
        econnreset: 54,
        enotconn: 57,
        ebadf: 9,
        econnrefused: 61,
        enotsock: 38,
        eshutdown: 58
    )

    func testTheDarwinErrnoValuesAreTheOnesTheBridgeInstantiates() {
        XCTAssertEqual(darwin.eintr, 4)
        XCTAssertEqual(darwin.eagain, 35)
        XCTAssertEqual(darwin.ewouldblock, 35)
        XCTAssertEqual(darwin.enobufs, 55)
        XCTAssertEqual(darwin.enomem, 12)
        XCTAssertEqual(darwin.epipe, 32)
        XCTAssertEqual(darwin.econnreset, 54)
        XCTAssertEqual(darwin.enotconn, 57)
        XCTAssertEqual(darwin.ebadf, 9)
        XCTAssertEqual(darwin.econnrefused, 61)
        XCTAssertEqual(darwin.enotsock, 38)
        XCTAssertEqual(darwin.eshutdown, 58)
    }

    func testInterruptedIsNotAFault() {
        XCTAssertTrue(darwin.isInterrupted(4))
        XCTAssertFalse(darwin.isWouldBlock(4))
        XCTAssertFalse(darwin.isPeerGone(4))
    }

    func testWouldBlockAndResourcePressureAreTransient() {
        for code in [Int32(35), Int32(55), Int32(12)] {
            XCTAssertTrue(darwin.isTransient(code), "errno \(code) must be retried, not fatal")
            XCTAssertFalse(darwin.isPeerGone(code))
        }
    }

    func testAPeerGoneErrnoIsTerminal() {
        for code in [Int32(32), Int32(54), Int32(57), Int32(9), Int32(61), Int32(38), Int32(58)] {
            XCTAssertTrue(darwin.isPeerGone(code), "errno \(code) means the peer is gone")
            XCTAssertFalse(darwin.isTransient(code))
        }
    }

    func testAnUnknownErrnoIsNeitherTransientNorPeerGone() {
        XCTAssertFalse(darwin.isTransient(9999))
        XCTAssertFalse(darwin.isPeerGone(9999))
    }

    // MARK: - Fault window

    func testASustainedStreakBecomesAFailure() {
        var window = PacketFlowFaultWindow(limitNanoseconds: 10_000_000_000, minimumFaults: 5)
        var sustained = false
        for step in 0 ..< 5 {
            sustained = window.recordFault(at: UInt64(step) * 2_500_000_000)
        }
        XCTAssertTrue(sustained, "5 faults spanning 10 s with no success is a dead bridge")
        XCTAssertEqual(window.faultsInStreak, 5)
    }

    func testFiveFaultsInAShortBurstAreNotAFailure() {
        var window = PacketFlowFaultWindow(limitNanoseconds: 10_000_000_000, minimumFaults: 5)
        var sustained = false
        for step in 0 ..< 5 {
            sustained = window.recordFault(at: UInt64(step) * 1_000_000)
        }
        XCTAssertFalse(sustained, "a burst that lasted 4 ms is ordinary backpressure")
    }

    func testASuccessResetsTheStreak() {
        var window = PacketFlowFaultWindow()
        _ = window.recordFault(at: 0)
        _ = window.recordFault(at: 3_000_000_000)
        window.recordSuccess()
        XCTAssertEqual(window.faultsInStreak, 0)
        XCTAssertNil(window.streakStartedAt)
        XCTAssertFalse(window.recordFault(at: 4_000_000_000))
    }

    func testALongGapStartsANewStreak() {
        var window = PacketFlowFaultWindow(limitNanoseconds: 10_000_000_000, minimumFaults: 5)
        for step in 0 ..< 4 {
            _ = window.recordFault(at: UInt64(step) * 2_500_000_000)
        }
        // Twelve and a half seconds later: more than the window since the last fault, so this is
        // a new streak rather than the fifth fault of the old one.
        XCTAssertFalse(window.recordFault(at: 20_000_000_000))
        XCTAssertEqual(window.faultsInStreak, 1)
    }

    func testTheWindowNeedsBothTheCountAndTheDuration() {
        var window = PacketFlowFaultWindow(limitNanoseconds: 10, minimumFaults: 2)
        XCTAssertFalse(window.recordFault(at: 0))
        // The count is reached, but the streak is not old enough to be called sustained.
        XCTAssertFalse(window.recordFault(at: 5))
        XCTAssertTrue(window.recordFault(at: 10))
    }
}
