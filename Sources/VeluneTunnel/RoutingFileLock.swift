import Darwin
import Foundation

// 锁文件始终保留；删除锁文件会让等待者与新写入者锁住不同 inode。
enum RoutingFileLock {
    static func withExclusiveAccess<T>(at file: URL, _ action: () throws -> T) throws -> T {
        let descriptor = file.path.withCString { Darwin.open($0, O_RDWR | O_CREAT | O_NOFOLLOW, S_IRUSR | S_IWUSR) }
        guard descriptor >= 0 else { throw DeviceRoutingStoreError.coordinationUnavailable }
        defer { Darwin.close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else { throw DeviceRoutingStoreError.coordinationUnavailable }
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR,
                  DispatchTime.now().uptimeNanoseconds < deadline else { throw DeviceRoutingStoreError.coordinationUnavailable }
            usleep(5_000)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try action()
    }
}
