/// 외장 저장장치 표시 여부의 공통 판정.
///
/// macOS 는 내장 SDXC reader(리더)에 꽂힌 SD 카드를 `Internal=true` 로 보고한다.
/// 내장 SSD와 구분하기 위해 Secure Digital protocol(프로토콜)이면서 실제로 분리 가능한
/// media(매체)인 경우에만 internal(내장) 예외를 허용한다.
enum ExternalMediaPolicy {
    static func shouldInclude(
        isInternal: Bool,
        busProtocol: String?,
        isRemovable: Bool?,
        isEjectable: Bool?
    ) -> Bool {
        if !isInternal { return true }

        return busProtocol == "Secure Digital"
            && (isRemovable == true || isEjectable == true)
    }
}

/// 한 장치만 확인할 때 마운트 표에서 같은 디스크의 모든 볼륨을 고른다.
/// 경로나 장치명이 모호하면 nil을 반환해 호출자가 전체 표를 확인하게 한다.
enum MountedDiskScope {
    typealias Entry = (source: String, path: String)

    case volumePath(String)
    case wholeDisk(String)

    func select(in entries: [Entry]) -> [Entry]? {
        let target: String
        switch self {
        case .volumePath(let path):
            let matches = entries.filter { $0.path == path }
            guard matches.count == 1, let whole = Self.wholeBSD(matches[0].source) else { return nil }
            target = whole
        case .wholeDisk(let bsd):
            guard Self.wholeBSD("/dev/" + bsd) == bsd else { return nil }
            target = bsd
        }

        var selected: [Entry] = []
        for entry in entries {
            guard let whole = Self.wholeBSD(entry.source) else { return nil }
            if whole == target { selected.append(entry) }
        }
        return selected
    }

    // disk1과 disk10을 구분하고 disk3s1s1 같은 APFS 스냅샷도 포함한다.
    private static func wholeBSD(_ source: String) -> String? {
        guard let match = source.wholeMatch(of: #/\/dev\/(disk(?:0|[1-9][0-9]*))(?:s(?:0|[1-9][0-9]*))*/#)
        else { return nil }
        return String(match.1)
    }
}
