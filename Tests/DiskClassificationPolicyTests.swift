import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
private enum DiskClassificationPolicyTests {
    static func main() {
        expect(ExternalMediaPolicy.shouldInclude(
            isInternal: false,
            busProtocol: "USB",
            isRemovable: false,
            isEjectable: true
        ), "external SSD remains included")

        expect(ExternalMediaPolicy.shouldInclude(
            isInternal: false,
            busProtocol: "Thunderbolt",
            isRemovable: nil,
            isEjectable: nil
        ), "external media remains included when optional flags are missing")

        expect(ExternalMediaPolicy.shouldInclude(
            isInternal: true,
            busProtocol: "Secure Digital",
            isRemovable: true,
            isEjectable: true
        ), "built-in SDXC reader media is included")

        expect(ExternalMediaPolicy.shouldInclude(
            isInternal: true,
            busProtocol: "Secure Digital",
            isRemovable: false,
            isEjectable: true
        ), "ejectable SD media is included when removable is false")

        expect(!ExternalMediaPolicy.shouldInclude(
            isInternal: true,
            busProtocol: "PCI",
            isRemovable: false,
            isEjectable: false
        ), "internal SSD remains excluded")

        expect(!ExternalMediaPolicy.shouldInclude(
            isInternal: true,
            busProtocol: "PCI",
            isRemovable: true,
            isEjectable: true
        ), "non-SD internal media remains excluded even with removable flags")

        expect(!ExternalMediaPolicy.shouldInclude(
            isInternal: true,
            busProtocol: "Secure Digital",
            isRemovable: false,
            isEjectable: false
        ), "non-removable Secure Digital device remains excluded")

        expect(!ExternalMediaPolicy.shouldInclude(
            isInternal: true,
            busProtocol: nil,
            isRemovable: nil,
            isEjectable: nil
        ), "internal media with missing attributes fails closed")

        let mounts: [MountedDiskScope.Entry] = [
            ("/dev/disk10s1", "/Volumes/SD"),
            ("/dev/disk1s1", "/Volumes/SSD"),
            ("/dev/disk1s2", "/Volumes/Backup"),
            ("/dev/disk1s3s1", "/Volumes/Other"),
            ("/dev/disk7", "/Volumes/SD/Nested")
        ]
        let selected = MountedDiskScope.volumePath("/Volumes/SSD")
        let siblings = ["/dev/disk1s1", "/dev/disk1s2", "/dev/disk1s3s1"]
        expect(selected.select(in: mounts)?.map(\.source) == siblings,
               "selected volume includes all siblings but skips an unrelated SD card")
        expect(MountedDiskScope.wholeDisk("disk1").select(in: mounts)?.map(\.source) == siblings,
               "submission and Finder use exact whole-disk identity")
        expect(MountedDiskScope.wholeDisk("disk7").select(in: mounts)?.map(\.path) == ["/Volumes/SD/Nested"],
               "nested mount belongs to its own source, not its parent directory")
        expect(MountedDiskScope.wholeDisk("disk8").select(in: mounts)?.isEmpty == true,
               "a fully unmounted target has no mounted siblings")
        expect(MountedDiskScope.wholeDisk("disk1s1").select(in: mounts) == nil,
               "a partition cannot identify the whole disk")
        expect(MountedDiskScope.volumePath("/missing").select(in: mounts) == nil,
               "a missing path needs full verification")
        expect(selected.select(in: mounts + [("/dev/disk8", "/Volumes/SSD")]) == nil,
               "an ambiguous path needs full verification")
        for source in ["/dev/disk", "/dev/disk01s1", "/dev/disk1s", "/dev/disk1s2extra", "/dev/disk1s1/"] {
            expect(selected.select(in: mounts + [(source, "/Volumes/Unknown")]) == nil,
                   "unknown source format needs full verification")
        }
        print("DiskClassificationPolicyTests: PASS")
    }
}
