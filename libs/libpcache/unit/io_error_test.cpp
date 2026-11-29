#include <algorithm>
#include <array>
#include <cache/config/config.hpp>
#include <cerrno>
#include <fstream>
#include <gtest/gtest.h>
#include <pthread.h>
#include <thread>

TEST (IoError, ConcurrentRequestsConsumeOneOccurrence) {
    const auto path = testing::TempDir () + "/io-error.toml";
    std::ofstream config_file (path);
    config_file << R"(
[faults]
[cache]
[[injection]]
type = "io-error"
file = "/file"
op = "write"
errno = "ENOSPC"
occurrence = 4
[[injection]]
type = "io-error"
file = "/file"
op = "read"
errno = "EIO"
occurrence = 4294967297
[[injection]]
type = "fsync-eio"
file = "/file"
timing = "before"
occurrence = 4294967297
)";
    config_file.close ();
    ASSERT_TRUE (config_file);

    cache::config::Config config;
    config.load_config (path);
    EXPECT_EQ (config.take_io_error ("/file", false), 0);
    EXPECT_EQ (config.take_sync_fault ("/file"), cache::config::SyncFault::none);

    std::array<int, 8> results{};
    pthread_barrier_t start;
    ASSERT_EQ (pthread_barrier_init (&start, nullptr, results.size ()), 0);
    std::vector<std::thread> workers;
    for (size_t i = 0; i < results.size (); ++i) {
        workers.emplace_back ([&, i] {
            pthread_barrier_wait (&start);
            results[i] = config.take_io_error ("/file", true);
        });
    }
    for (auto& worker : workers)
        worker.join ();
    pthread_barrier_destroy (&start);
    EXPECT_EQ (std::count (results.begin (), results.end (), -ENOSPC), 1);
    EXPECT_EQ (std::count (results.begin (), results.end (), 0), 7);
    EXPECT_EQ (config.take_io_error ("/file", true), 0);
}
