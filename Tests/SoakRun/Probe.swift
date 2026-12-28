import Darwin
import Foundation

struct Usage {
    var cpu = 0.0
    var footprint = 0.0
    var lifetimePeak = 0.0
    var logicalWrites = 0.0
    var diskWrites = 0.0
    var interruptWakes = 0.0
    var idleWakes = 0.0

    static func of(_ pid: Int32 = getpid()) -> Usage {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard status == 0 else { return Usage() }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ticks = Double(info.ri_user_time + info.ri_system_time)
        return Usage(
            cpu: ticks * Double(base.numer) / Double(base.denom) / 1e9,
            footprint: Double(info.ri_phys_footprint) / 1_048_576,
            lifetimePeak: Double(info.ri_lifetime_max_phys_footprint) / 1_048_576,
            logicalWrites: Double(info.ri_logical_writes) / 1e6,
            diskWrites: Double(info.ri_diskio_byteswritten) / 1e6,
            interruptWakes: Double(info.ri_interrupt_wkups),
            idleWakes: Double(info.ri_pkg_idle_wkups)
        )
    }
}

final class PeakWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0.0
    private var running = true

    init() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let now = Usage.of().footprint
                lock.withLock { peak = max(peak, now) }
                usleep(200_000)
            }
        }
    }

    func take() -> Double {
        lock.withLock {
            defer { peak = 0 }
            return peak
        }
    }

    func stop() { lock.withLock { running = false } }
}

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

func f(_ value: Double, _ places: Int = 1) -> String { String(format: "%.\(places)f", value) }

struct Handles {
    var files = 0
    var sockets = 0
    var pipes = 0
    var other = 0
    var total: Int { files + sockets + pipes + other }

    static func now() -> Handles {
        var handles = Handles()
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: 8_192)
        let size = Int32(list.count * MemoryLayout<proc_fdinfo>.stride)
        let used = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &list, size)
        for entry in list.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) {
            switch Int32(entry.proc_fdtype) {
            case PROX_FDTYPE_VNODE: handles.files += 1
            case PROX_FDTYPE_SOCKET: handles.sockets += 1
            case PROX_FDTYPE_PIPE: handles.pipes += 1
            default: handles.other += 1
            }
        }
        return handles
    }
}

func threadCount() -> Int {
    var info = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size else { return -1 }
    return Int(info.pti_threadnum)
}

func portCount() -> Int {
    var names: mach_port_name_array_t?
    var types: mach_port_type_array_t?
    var nameCount: mach_msg_type_number_t = 0
    var typeCount: mach_msg_type_number_t = 0
    guard mach_port_names(mach_task_self_, &names, &nameCount, &types, &typeCount) == KERN_SUCCESS
    else { return -1 }
    if let names {
        vm_deallocate(
            mach_task_self_, vm_address_t(bitPattern: names),
            vm_size_t(Int(nameCount) * MemoryLayout<mach_port_name_t>.stride))
    }
    if let types {
        vm_deallocate(
            mach_task_self_, vm_address_t(bitPattern: types),
            vm_size_t(Int(typeCount) * MemoryLayout<mach_port_type_t>.stride))
    }
    return Int(nameCount)
}

func mallocMB() -> Double {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return Double(stats.size_in_use) / 1_048_576
}
