#include <napi/native_api.h>
#include <libssh2.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <unistd.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

namespace {
using namespace std::chrono_literals;

struct Event {
    const char *name;
    std::string bytes;
};

void Dispatch(napi_env env, napi_value callback, void *, void *data)
{
    std::unique_ptr<Event> event(static_cast<Event *>(data));
    if (!env || !callback) return;
    napi_value args[2], receiver;
    void *buffer;
    if (napi_create_string_utf8(env, event->name, NAPI_AUTO_LENGTH, &args[0]) != napi_ok ||
        napi_create_arraybuffer(env, event->bytes.size(), &buffer, &args[1]) != napi_ok) return;
    if (!event->bytes.empty()) std::memcpy(buffer, event->bytes.data(), event->bytes.size());
    napi_get_undefined(env, &receiver);
    napi_call_function(env, receiver, callback, 2, args, nullptr);
}

void Clear(std::string &text)
{
    volatile char *p = text.data();
    for (size_t i = 0; i < text.size(); ++i) p[i] = 0;
    text.clear();
}

// Only the worker touches libssh2. The ArkTS thread can enqueue input or
// interrupt a blocked network operation, but never replace an active socket.
class Connection {
public:
    napi_threadsafe_function callback = nullptr;

    void Stop()
    {
        std::lock_guard<std::mutex> lock(mutex);
        stopped = true;
        if (fd >= 0) shutdown(fd, SHUT_RDWR);
        Clear(password);
        Clear(input);
        ready.notify_one();
    }

    bool Authenticate(const std::string &user, const std::string &secret)
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (stopped || !awaitingTrust || user.empty() || secret.empty()) return false;
        awaitingTrust = false;
        username = user;
        password = secret;
        ready.notify_one();
        return true;
    }

    bool Send(const std::string &bytes)
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (stopped || wake < 0 || input.size() + bytes.size() > 1024 * 1024) return false;
        // Wake the worker only when a new batch of input arrives. It takes
        // the same lock before consuming the batch.
        if (input.empty()) {
            int rc;
            do { rc = eventfd_write(wake, 1); } while (rc < 0 && errno == EINTR);
            if (rc < 0 && errno != EAGAIN) return false;
        }
        input.append(bytes);
        return true;
    }

    bool KeepAlive(bool active)
    {
        std::lock_guard<std::mutex> lock(mutex);
        const int enabled = active ? 1 : 0;
        return stopped || (fd >= 0 && !setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &enabled, sizeof(enabled)));
    }

    void Run(const std::string &host, int port)
    {
        const char *result = Start(host, port);
        if (!stopped) Emit(result);
        Stop();
        if (session) {
            libssh2_session_set_blocking(session, 1);
            libssh2_session_free(session); // frees the channel as well
        }
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (fd >= 0) close(fd);
            fd = -1;
            if (wake >= 0) close(wake);
            wake = -1;
        }
        if (callback) napi_release_threadsafe_function(callback, napi_tsfn_release);
    }

private:
    std::mutex mutex;
    std::condition_variable ready;
    std::atomic<bool> stopped{false};
    bool awaitingTrust = false;
    std::string username, password, input;
    int fd = -1;
    int wake = -1;
    LIBSSH2_SESSION *session = nullptr;
    LIBSSH2_CHANNEL *channel = nullptr;

    bool Emit(const char *name, const char *data = "", size_t size = 0)
    {
        if (!callback || stopped) return false;
        auto *event = new Event{name, std::string(data, size)};
        napi_status rc = napi_call_threadsafe_function(callback, event, napi_tsfn_blocking);
        if (rc == napi_ok) return true;
        delete event;
        if (rc == napi_closing) callback = nullptr;
        return false;
    }

    bool Dial(const std::string &host, int port)
    {
        addrinfo hints{};
        hints.ai_socktype = SOCK_STREAM;
        hints.ai_family = AF_UNSPEC;
        addrinfo *list = nullptr;
        if (getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &list) != 0) return false;
        std::unique_ptr<addrinfo, decltype(&freeaddrinfo)> addresses(list, freeaddrinfo);
        for (auto *addr = list; addr && !stopped; addr = addr->ai_next) {
            std::unique_lock<std::mutex> lock(mutex);
            if (stopped) return false;
            fd = socket(addr->ai_family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, addr->ai_protocol);
            if (fd < 0) continue;
            if (connect(fd, addr->ai_addr, addr->ai_addrlen) == 0) break;
            if (errno == EINPROGRESS) {
                pollfd pfd{fd, POLLOUT, 0};
                int error = 0;
                socklen_t len = sizeof(error);
                lock.unlock();
                int rc = poll(&pfd, 1, 12000);
                lock.lock();
                if (rc > 0 && !getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) && !error) break;
            }
            close(fd);
            fd = -1;
        }
        if (fd < 0 || stopped) return false;
        int idle = 30, interval = 10, retries = 3;
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, sizeof(interval));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &retries, sizeof(retries));
        return true;
    }

    const char *Start(const std::string &host, int port)
    {
        static const int init = libssh2_init(0);
        if (init || !Dial(host, port) || !(session = libssh2_session_init())) return "closed";
        libssh2_session_set_timeout(session, 15000);
        if (libssh2_session_handshake(session, fd) != 0) return "closed";
        const char *hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256);
        if (!hash) return "closed";
        std::unique_lock<std::mutex> lock(mutex);
        awaitingTrust = true;
        lock.unlock();
        if (!Emit("fingerprint", hash, 32)) return "closed";

        // No username, password, auth-method query or second connection before
        // the caller explicitly authorises this exact handshake.
        lock.lock();
        if (!ready.wait_for(lock, 180s, [this] { return stopped || !awaitingTrust; }) || stopped) return "closed";
        std::string secret;
        secret.swap(password);
        lock.unlock();
        const int rc = libssh2_userauth_password_ex(session, username.data(), username.size(),
                                                   secret.data(), secret.size(), nullptr);
        Clear(secret);
        if (rc == LIBSSH2_ERROR_AUTHENTICATION_FAILED || rc == LIBSSH2_ERROR_PASSWORD_EXPIRED) return "denied";
        if (rc || stopped) return "closed";
        channel = libssh2_channel_open_session(session);
        if (!channel || libssh2_channel_handle_extended_data2(channel, LIBSSH2_CHANNEL_EXTENDED_DATA_MERGE) ||
            libssh2_channel_request_pty(channel, "xterm") || libssh2_channel_shell(channel)) return "ptyFailed";
        libssh2_session_set_blocking(session, 0);
        wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
        if (wake < 0) return "closed";
        if (!Emit("opened")) return "closed";
        return Pump();
    }

    const char *Pump()
    {
        std::string pending;
        char buffer[16384];
        while (!stopped) {
            if (pending.empty()) {
                std::lock_guard<std::mutex> lock(mutex);
                pending.swap(input);
            }
            short events = POLLIN;
            bool more = false;
            if (!pending.empty()) {
                // libssh2 requires the exact same buffer on EAGAIN.
                auto n = libssh2_channel_write(channel, pending.data(), pending.size());
                if (n > 0) {
                    pending.erase(0, n);
                    more = !pending.empty();
                }
                else if (n < 0 && n != LIBSSH2_ERROR_EAGAIN) return "closed";
                if (libssh2_session_block_directions(session) & LIBSSH2_SESSION_BLOCK_OUTBOUND) events |= POLLOUT;
            }
            const bool windowClosed = !pending.empty() && libssh2_channel_window_write(channel) == 0;
            auto n = libssh2_channel_read(channel, buffer, sizeof(buffer));
            if (n > 0) {
                if (!Emit("data", buffer, n)) return "closed";
                continue;
            }
            if (libssh2_channel_eof(channel)) return "exit";
            if (n < 0 && n != LIBSSH2_ERROR_EAGAIN) return "closed";
            // A window adjustment may be consumed without returning shell data.
            if (more || (windowClosed && libssh2_channel_window_write(channel) > 0)) continue;
            if (libssh2_session_block_directions(session) & LIBSSH2_SESSION_BLOCK_OUTBOUND) events |= POLLOUT;
            // No periodic wake-ups. Incoming SSH traffic, shutdown or a local
            // keystroke wakes the worker, including while the page is detached.
            pollfd sockets[] = {{fd, events, 0}, {wake, POLLIN, 0}};
            // Don't consume the next batch's wake-up while an earlier write
            // is waiting for the remote window to open.
            int rc = poll(sockets, pending.empty() ? 2 : 1, -1);
            if (rc < 0 && errno != EINTR) return "closed";
            if (rc < 0) continue;
            if (sockets[1].revents & (POLLERR | POLLHUP | POLLNVAL)) return "closed";
            if (sockets[1].revents & POLLIN) {
                eventfd_t count;
                if (eventfd_read(wake, &count) < 0 && errno != EINTR) return "closed";
            }
            const short revents = sockets[0].revents;
            if (!(revents & POLLIN) && (revents & (POLLERR | POLLHUP | POLLNVAL))) return "closed";
            if ((revents & POLLIN) && recv(fd, buffer, 1, MSG_PEEK) == 0) return "closed";
        }
        return "closed";
    }
};

using Handle = std::shared_ptr<Connection>;

bool StringArg(napi_env env, napi_value arg, std::string &value)
{
    size_t size;
    if (napi_get_value_string_utf8(env, arg, nullptr, 0, &size) != napi_ok || size > 1024 * 1024) return false;
    value.resize(size);
    return napi_get_value_string_utf8(env, arg, value.data(), size + 1, &size) == napi_ok;
}

enum class Method { Authenticate, Send, KeepAlive, Close };

template<Method method>
napi_value Invoke(napi_env env, napi_callback_info info)
{
    napi_value self, args[2];
    size_t count = 2;
    void *wrapped;
    if (napi_get_cb_info(env, info, &count, args, &self, nullptr) != napi_ok ||
        napi_unwrap(env, self, &wrapped) != napi_ok) return nullptr;
    auto &conn = *static_cast<Handle *>(wrapped);
    std::string arg, password;
    if (method == Method::Close) {
        conn->Stop();
    } else if (method == Method::KeepAlive) {
        bool active;
        if (count != 1 || napi_get_value_bool(env, args[0], &active) != napi_ok || !conn->KeepAlive(active)) {
            napi_throw_error(env, nullptr, "Cannot update SSH socket keepalive");
        }
    } else if (method == Method::Authenticate) {
        bool accepted = count == 2 && StringArg(env, args[0], arg) && StringArg(env, args[1], password) &&
                        conn->Authenticate(arg, password);
        Clear(password);
        if (!accepted) napi_throw_error(env, nullptr, "SSH authentication unavailable");
    } else if (count != 1 || !StringArg(env, args[0], arg) || !conn->Send(arg)) {
        napi_throw_error(env, nullptr, "SSH input unavailable");
    }
    return nullptr;
}

napi_value Connect(napi_env env, napi_callback_info info)
{
    napi_value args[3], object, name;
    size_t count = 3;
    std::string host;
    int32_t port;
    if (napi_get_cb_info(env, info, &count, args, nullptr, nullptr) != napi_ok || count != 3 ||
        !StringArg(env, args[0], host) || host.empty() || host.find('\0') != std::string::npos ||
        napi_get_value_int32(env, args[1], &port) != napi_ok || port < 1 || port > 65535) {
        napi_throw_error(env, nullptr, "Invalid SSH target");
        return nullptr;
    }
    auto conn = std::make_shared<Connection>();
    auto holder = std::make_unique<Handle>(conn);
    napi_property_descriptor methods[] = {
        {"authenticate", nullptr, Invoke<Method::Authenticate>, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"send", nullptr, Invoke<Method::Send>, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"keepAlive", nullptr, Invoke<Method::KeepAlive>, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"close", nullptr, Invoke<Method::Close>, nullptr, nullptr, nullptr, napi_default, nullptr}
    };
    auto finalize = [](napi_env, void *ptr, void *) {
        std::unique_ptr<Handle> handle(static_cast<Handle *>(ptr));
        (*handle)->Stop();
    };
    if (napi_create_object(env, &object) != napi_ok || napi_define_properties(env, object, 4, methods) != napi_ok ||
        napi_wrap(env, object, holder.get(), finalize, nullptr, nullptr) != napi_ok) {
        napi_throw_error(env, nullptr, "Cannot create SSH transport");
        return nullptr;
    }
    holder.release();
    napi_create_string_utf8(env, "WrtSsh", NAPI_AUTO_LENGTH, &name);
    if (napi_create_threadsafe_function(env, args[2], nullptr, name, 32, 1, nullptr, nullptr, nullptr,
                                        Dispatch, &conn->callback) != napi_ok) {
        napi_throw_error(env, nullptr, "Cannot create SSH callback");
        return nullptr;
    }
    std::thread([conn, host, port] { conn->Run(host, port); }).detach();
    return object;
}

napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor connect = {"connect", nullptr, Connect, nullptr, nullptr, nullptr, napi_default, nullptr};
    napi_define_properties(env, exports, 1, &connect);
    return exports;
}

napi_module module = {1, 0, nullptr, Init, "wrtssh", nullptr, {nullptr}};
__attribute__((constructor)) void Register() { napi_module_register(&module); }
} // namespace
