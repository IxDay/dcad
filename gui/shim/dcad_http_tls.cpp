// Streaming HTTP/1.1 client backed by BoringSSL.
//
// This replaces the platform HTTP stacks (NSURLSession, WinHTTP, libcurl) for
// agent traffic. The anonymous free gateway only serves the official OpenCode
// client's TLS ClientHello; stock BoringSSL produces that ClientHello, while
// the OS stacks and OpenSSL/rustls do not. The rest of the client is a small
// HTTP/1.1 implementation so responses keep streaming to the D callbacks.
//
// The CA bundle is embedded at build time (build/dcad_ca_bundle.h), so the
// shim does not depend on a platform certificate store.

#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include "dcad_ca_bundle.h"

#include <algorithm>
#include <chrono>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
using dcad_socket = SOCKET;
using dcad_socklen = int;
#define DCAD_BAD_SOCKET INVALID_SOCKET
#define dcad_close_socket closesocket
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
using dcad_socket = int;
using dcad_socklen = socklen_t;
#define DCAD_BAD_SOCKET (-1)
#define dcad_close_socket close
#endif

extern "C" {

typedef struct DcadHttpHeader {
    const char* name;
    const char* value;
} DcadHttpHeader;

typedef struct DcadHttpRequest {
    const char* url;
    const DcadHttpHeader* headers;
    int headerCount;
    const char* body;
    size_t bodyLength;
    int timeoutSeconds;
} DcadHttpRequest;

typedef struct DcadHttpResult {
    int status;
    char* error;
} DcadHttpResult;

typedef int (*DcadHttpChunkFn)(const char* bytes, size_t length, void* userData);
typedef int (*DcadHttpCancelFn)(void* userData);

} // extern "C"

namespace {

using clock_type = std::chrono::steady_clock;

char* copy_error(const char* text) {
    if (text == nullptr) return nullptr;
    const size_t length = std::strlen(text);
    char* buffer = static_cast<char*>(std::malloc(length + 1));
    if (buffer == nullptr) return nullptr;
    std::memcpy(buffer, text, length + 1);
    return buffer;
}

long long now_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               clock_type::now().time_since_epoch()).count();
}

#ifdef _WIN32
void ensure_winsock() {
    static std::once_flag once;
    std::call_once(once, [] {
        WSADATA data;
        WSAStartup(MAKEWORD(2, 2), &data);
    });
}
#else
void ensure_winsock() {}
#endif

int socket_error() {
#ifdef _WIN32
    return WSAGetLastError();
#else
    return errno;
#endif
}

std::string socket_error_text(int code) {
#ifdef _WIN32
    char buffer[256];
    if (FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                       nullptr, static_cast<DWORD>(code), 0, buffer,
                       sizeof buffer, nullptr) != 0) {
        std::string text(buffer);
        while (text.size() && (text.back() == '\n' || text.back() == '\r'))
            text.pop_back();
        if (text.size()) return text;
    }
    return "socket error " + std::to_string(code);
#else
    return std::strerror(code);
#endif
}

bool set_nonblocking(dcad_socket socket) {
#ifdef _WIN32
    u_long mode = 1;
    return ioctlsocket(socket, FIONBIO, &mode) == 0;
#else
    const int flags = fcntl(socket, F_GETFL, 0);
    return flags >= 0 && fcntl(socket, F_SETFL, flags | O_NONBLOCK) == 0;
#endif
}

// Wait for the socket with a short tick so cancellation stays responsive.
// Returns 1 when ready, 0 on timeout, -1 on error.
int wait_socket(dcad_socket socket, bool forWrite, int timeoutMs) {
    fd_set readSet;
    fd_set writeSet;
    FD_ZERO(&readSet);
    FD_ZERO(&writeSet);
    if (forWrite) FD_SET(socket, &writeSet);
    else FD_SET(socket, &readSet);
    timeval timeout;
    timeout.tv_sec = timeoutMs / 1000;
    timeout.tv_usec = (timeoutMs % 1000) * 1000;
#ifdef _WIN32
    const int result = select(0, forWrite ? nullptr : &readSet,
                              forWrite ? &writeSet : nullptr, nullptr, &timeout);
#else
    const int result = select(socket + 1, forWrite ? nullptr : &readSet,
                              forWrite ? &writeSet : nullptr, nullptr, &timeout);
#endif
    if (result < 0) return -1;
    return result > 0 ? 1 : 0;
}

struct Deadline {
    long long at;
    bool tick(DcadHttpCancelFn cancelled, void* userData, std::string& error) {
        if (cancelled != nullptr && cancelled(userData) != 0) {
            error = "cancelled";
            return false;
        }
        if (now_ms() >= at) {
            error = "request timed out";
            return false;
        }
        return true;
    }
};

dcad_socket open_tcp(const std::string& host, int port, long long deadline,
                     DcadHttpCancelFn cancelled, void* userData,
                     std::string& error) {
    ensure_winsock();
    addrinfo hints;
    std::memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portText[16];
    std::snprintf(portText, sizeof portText, "%d", port);
    addrinfo* addresses = nullptr;
    if (getaddrinfo(host.c_str(), portText, &hints, &addresses) != 0) {
        error = "cannot resolve " + host;
        return DCAD_BAD_SOCKET;
    }

    dcad_socket connected = DCAD_BAD_SOCKET;
    for (addrinfo* address = addresses; address != nullptr;
         address = address->ai_next) {
        dcad_socket socket = ::socket(address->ai_family, address->ai_socktype,
                                      address->ai_protocol);
        if (socket == DCAD_BAD_SOCKET) continue;
        if (!set_nonblocking(socket)) {
            dcad_close_socket(socket);
            continue;
        }
        const int result = connect(socket, address->ai_addr,
                                   static_cast<int>(address->ai_addrlen));
        if (result == 0) {
            connected = socket;
            break;
        }
        bool pending = false;
#ifdef _WIN32
        pending = WSAGetLastError() == WSAEWOULDBLOCK;
#else
        pending = errno == EINPROGRESS;
#endif
        if (!pending) {
            dcad_close_socket(socket);
            continue;
        }
        bool ready = false;
        while (true) {
            if (cancelled != nullptr && cancelled(userData) != 0) {
                error = "cancelled";
                break;
            }
            if (now_ms() >= deadline) {
                error = "connect timed out";
                break;
            }
            const int waited = wait_socket(socket, true, 100);
            if (waited < 0) {
                error = socket_error_text(socket_error());
                break;
            }
            if (waited == 0) continue;
            int pendingError = 0;
            dcad_socklen length = sizeof pendingError;
            if (getsockopt(socket, SOL_SOCKET, SO_ERROR,
                           reinterpret_cast<char*>(&pendingError),
                           &length) != 0) {
                error = socket_error_text(socket_error());
                break;
            }
            if (pendingError != 0) {
                error = socket_error_text(pendingError);
                break;
            }
            ready = true;
            break;
        }
        if (ready) {
            connected = socket;
            break;
        }
        dcad_close_socket(socket);
    }
    freeaddrinfo(addresses);
    if (connected == DCAD_BAD_SOCKET && error.empty())
        error = "cannot connect to " + host;
    return connected;
}

std::string ssl_error_text(SSL* ssl, int result) {
    const int code = SSL_get_error(ssl, result);
    char buffer[256];
    unsigned long packed = ERR_get_error();
    if (packed != 0) {
        ERR_error_string_n(packed, buffer, sizeof buffer);
        ERR_clear_error();
        return buffer;
    }
    switch (code) {
        case SSL_ERROR_ZERO_RETURN: return "connection closed";
        case SSL_ERROR_SYSCALL: return "TLS socket error: " + socket_error_text(socket_error());
        case SSL_ERROR_SSL: return "TLS protocol error";
        default: return "TLS error " + std::to_string(code);
    }
}

SSL_CTX* shared_context(std::string& error) {
    static std::once_flag once;
    static SSL_CTX* context = nullptr;
    static std::string failure;
    std::call_once(once, [] {
        SSL_CTX* created = SSL_CTX_new(TLS_client_method());
        if (created == nullptr) {
            failure = "cannot create TLS context";
            return;
        }
        SSL_CTX_set_verify(created, SSL_VERIFY_PEER, nullptr);
        X509_STORE* store = SSL_CTX_get_cert_store(created);
        BIO* input = BIO_new_mem_buf(kDcadCaBundlePem,
                                     static_cast<int>(kDcadCaBundleLength));
        if (input == nullptr) {
            failure = "cannot read CA bundle";
            SSL_CTX_free(created);
            return;
        }
        int loaded = 0;
        while (X509* certificate = PEM_read_bio_X509(input, nullptr, nullptr,
                                                     nullptr)) {
            X509_STORE_add_cert(store, certificate);
            X509_free(certificate);
            ++loaded;
        }
        ERR_clear_error();
        BIO_free(input);
        if (loaded == 0) {
            failure = "CA bundle contains no certificates";
            SSL_CTX_free(created);
            return;
        }
        context = created;
    });
    if (context == nullptr) error = failure.empty() ? "TLS init failed" : failure;
    return context;
}

bool tls_connect(SSL* ssl, dcad_socket socket, Deadline& deadline,
                 DcadHttpCancelFn cancelled, void* userData,
                 std::string& error) {
    while (true) {
        ERR_clear_error();
        const int result = SSL_connect(ssl);
        if (result == 1) return true;
        const int code = SSL_get_error(ssl, result);
        if (code == SSL_ERROR_WANT_READ || code == SSL_ERROR_WANT_WRITE) {
            if (!deadline.tick(cancelled, userData, error)) return false;
            const int waited = wait_socket(socket, code == SSL_ERROR_WANT_WRITE,
                                           100);
            if (waited < 0) {
                error = socket_error_text(socket_error());
                return false;
            }
            continue;
        }
        error = ssl_error_text(ssl, result);
        return false;
    }
}

bool tls_write_all(SSL* ssl, dcad_socket socket, const char* data, size_t length,
                   Deadline& deadline, DcadHttpCancelFn cancelled,
                   void* userData, std::string& error) {
    size_t written = 0;
    while (written < length) {
        ERR_clear_error();
        const int chunk = static_cast<int>(
            std::min<size_t>(length - written, 1 << 20));
        const int result = SSL_write(ssl, data + written, chunk);
        if (result > 0) {
            written += static_cast<size_t>(result);
            continue;
        }
        const int code = SSL_get_error(ssl, result);
        if (code == SSL_ERROR_WANT_READ || code == SSL_ERROR_WANT_WRITE) {
            if (!deadline.tick(cancelled, userData, error)) return false;
            const int waited = wait_socket(socket, code == SSL_ERROR_WANT_WRITE,
                                           100);
            if (waited < 0) {
                error = socket_error_text(socket_error());
                return false;
            }
            continue;
        }
        error = ssl_error_text(ssl, result);
        return false;
    }
    return true;
}

// Read some bytes; 0 means the peer closed the stream.
int tls_read_some(SSL* ssl, dcad_socket socket, char* buffer, int capacity,
                  Deadline& deadline, DcadHttpCancelFn cancelled,
                  void* userData, std::string& error, bool& aborted) {
    while (true) {
        ERR_clear_error();
        const int result = SSL_read(ssl, buffer, capacity);
        if (result > 0) return result;
        const int code = SSL_get_error(ssl, result);
        if (code == SSL_ERROR_ZERO_RETURN) return 0;
        if (code == SSL_ERROR_WANT_READ || code == SSL_ERROR_WANT_WRITE) {
            if (!deadline.tick(cancelled, userData, error)) {
                aborted = true;
                return -1;
            }
            const int waited = wait_socket(socket, code == SSL_ERROR_WANT_WRITE,
                                           100);
            if (waited < 0) {
                error = socket_error_text(socket_error());
                return -1;
            }
            continue;
        }
        error = ssl_error_text(ssl, result);
        return -1;
    }
}

std::string lower_ascii(std::string text) {
    for (char& c : text) c = static_cast<char>(std::tolower(
        static_cast<unsigned char>(c)));
    return text;
}

std::string trim(const std::string& text) {
    size_t begin = 0;
    size_t end = text.size();
    while (begin < end && std::isspace(static_cast<unsigned char>(text[begin])))
        ++begin;
    while (end > begin && std::isspace(static_cast<unsigned char>(text[end - 1])))
        --end;
    return text.substr(begin, end - begin);
}

struct Url {
    bool tls = true;
    std::string host;
    int port = 443;
    std::string path = "/";
};

bool parse_url(const std::string& text, Url& url, std::string& error) {
    const size_t schemeEnd = text.find("://");
    if (schemeEnd == std::string::npos) {
        error = "invalid HTTP URL";
        return false;
    }
    const std::string scheme = lower_ascii(text.substr(0, schemeEnd));
    if (scheme == "https") url.tls = true;
    else if (scheme == "http") url.tls = false;
    else {
        error = "unsupported URL scheme";
        return false;
    }
    url.port = url.tls ? 443 : 80;
    size_t begin = schemeEnd + 3;
    size_t end = text.find('/', begin);
    std::string authority = text.substr(begin, end == std::string::npos
                                                   ? std::string::npos
                                                   : end - begin);
    if (end != std::string::npos) url.path = text.substr(end);
    if (authority.empty()) {
        error = "invalid HTTP URL";
        return false;
    }
    if (authority[0] == '[') {
        const size_t close = authority.find(']');
        if (close == std::string::npos) {
            error = "invalid HTTP URL";
            return false;
        }
        url.host = authority.substr(1, close - 1);
        if (close + 1 < authority.size() && authority[close + 1] == ':')
            url.port = std::atoi(authority.c_str() + close + 2);
    } else {
        const size_t colon = authority.rfind(':');
        if (colon == std::string::npos) {
            url.host = authority;
        } else {
            url.host = authority.substr(0, colon);
            url.port = std::atoi(authority.c_str() + colon + 1);
        }
    }
    if (url.host.empty() || url.port <= 0 || url.port > 65535) {
        error = "invalid HTTP URL";
        return false;
    }
    return true;
}

struct BodyReader {
    enum class Mode { Close, Length, Chunked };
    enum class State { Size, Data, DataEnd, Trailers, Done };

    Mode mode = Mode::Close;
    State state = State::Size;
    long long remaining = -1;
    bool aborted = false;

    DcadHttpChunkFn onChunk = nullptr;
    void* userData = nullptr;

    bool emit(const char* bytes, size_t length) {
        if (aborted || length == 0) return true;
        if (onChunk != nullptr && onChunk(bytes, length, userData) != 0) {
            aborted = true;
            return false;
        }
        return true;
    }

    bool feed(const char* data, size_t length) {
        if (aborted) return false;
        if (mode == Mode::Close) return emit(data, length);
        if (mode == Mode::Length) {
            const size_t take = static_cast<size_t>(
                std::min<long long>(remaining, static_cast<long long>(length)));
            if (!emit(data, take)) return false;
            remaining -= static_cast<long long>(take);
            if (remaining == 0) state = State::Done;
            return true;
        }
        while (length > 0 && state != State::Done) {
            if (state == State::Size || state == State::Trailers) {
                const char* newline = static_cast<const char*>(
                    std::memchr(data, '\n', length));
                if (newline == nullptr) {
                    line.append(data, length);
                    return true;
                }
                const size_t taken = static_cast<size_t>(newline - data) + 1;
                line.append(data, taken);
                data += taken;
                length -= taken;
                std::string entry = line;
                line.clear();
                if (entry.size() >= 2 && entry[entry.size() - 2] == '\r')
                    entry.resize(entry.size() - 2);
                else if (entry.size() >= 1 && entry.back() == '\n')
                    entry.pop_back();
                entry = trim(entry);
                if (state == State::Trailers) {
                    if (entry.empty()) state = State::Done;
                    continue;
                }
                const size_t semicolon = entry.find(';');
                if (semicolon != std::string::npos)
                    entry.resize(semicolon);
                entry = trim(entry);
                char* end = nullptr;
                const unsigned long long size =
                    std::strtoull(entry.c_str(), &end, 16);
                if (entry.empty() || end == entry.c_str() || size > (1ull << 40)) {
                    aborted = true;
                    return false;
                }
                remaining = static_cast<long long>(size);
                if (remaining == 0) state = State::Trailers;
                else state = State::Data;
            } else if (state == State::Data) {
                const size_t take = static_cast<size_t>(
                    std::min<long long>(remaining, static_cast<long long>(length)));
                if (!emit(data, take)) return false;
                remaining -= static_cast<long long>(take);
                data += take;
                length -= take;
                if (remaining == 0) state = State::DataEnd;
            } else if (state == State::DataEnd) {
                const char* newline = static_cast<const char*>(
                    std::memchr(data, '\n', length));
                if (newline == nullptr) {
                    line.append(data, length);
                    return true;
                }
                const size_t taken = static_cast<size_t>(newline - data) + 1;
                line.append(data, taken);
                data += taken;
                length -= taken;
                line.clear();
                state = State::Size;
            }
        }
        return true;
    }

    std::string line;
};

std::string build_request_head(const DcadHttpRequest* request, const Url& url) {
    std::string head = "POST " + url.path + " HTTP/1.1\r\n";
    head += "Host: " + url.host;
    const bool defaultPort = (url.tls && url.port == 443)
        || (!url.tls && url.port == 80);
    if (!defaultPort) head += ":" + std::to_string(url.port);
    head += "\r\n";

    for (int i = 0; i < request->headerCount; ++i) {
        const DcadHttpHeader& header = request->headers[i];
        if (header.name == nullptr || header.value == nullptr) continue;
        const std::string name = lower_ascii(header.name);
        if (name == "host" || name == "content-length" ||
            name == "connection" || name == "transfer-encoding")
            continue;
        head += header.name;
        head += ": ";
        head += header.value;
        head += "\r\n";
    }
    head += "Content-Length: " + std::to_string(request->bodyLength) + "\r\n";
    head += "Connection: close\r\n\r\n";
    return head;
}

} // namespace

extern "C" int dcad_http_post_stream(const DcadHttpRequest* request,
                                     DcadHttpChunkFn onChunk,
                                     DcadHttpCancelFn cancelled,
                                     void* userData,
                                     DcadHttpResult* resultOut) {
    if (resultOut == nullptr) return -1;
    resultOut->status = 0;
    resultOut->error = nullptr;
    if (request == nullptr || request->url == nullptr) {
        resultOut->error = copy_error("invalid HTTP request");
        return -1;
    }

    Url url;
    std::string error;
    if (!parse_url(request->url, url, error)) {
        resultOut->error = copy_error(error.c_str());
        return -1;
    }

    const long long timeout = (request->timeoutSeconds > 0
                                   ? request->timeoutSeconds : 120) * 1000ll;
    Deadline deadline{now_ms() + timeout};
    auto bump = [&deadline, timeout] { deadline.at = now_ms() + timeout; };

    dcad_socket socket = open_tcp(url.host, url.port, deadline.at, cancelled,
                                  userData, error);
    if (socket == DCAD_BAD_SOCKET) {
        if (cancelled != nullptr && cancelled(userData) != 0)
            error = "cancelled";
        resultOut->error = copy_error(error.c_str());
        return 0;
    }

    SSL_CTX* context = nullptr;
    SSL* ssl = nullptr;
    bool aborted = false;
    int status = 0;

    do {
        if (url.tls) {
            context = shared_context(error);
            if (context == nullptr) break;
            ssl = SSL_new(context);
            if (ssl == nullptr) {
                error = "cannot create TLS session";
                break;
            }
            SSL_set_tlsext_host_name(ssl, url.host.c_str());
            SSL_set1_host(ssl, url.host.c_str());
            if (SSL_set_fd(ssl, static_cast<int>(socket)) != 1) {
                error = "cannot attach TLS socket";
                break;
            }
            if (!tls_connect(ssl, socket, deadline, cancelled, userData, error))
                break;
        }

        const std::string head = build_request_head(request, url);
        auto write_all = [&](const char* data, size_t length) {
            if (ssl == nullptr) {
                size_t written = 0;
                while (written < length) {
                    const int part = static_cast<int>(
                        std::min<size_t>(length - written, 1 << 20));
#ifdef _WIN32
                    const int result = send(socket, data + written, part, 0);
#else
                    const int result = static_cast<int>(
                        write(socket, data + written, part));
#endif
                    if (result > 0) {
                        written += static_cast<size_t>(result);
                        bump();
                        continue;
                    }
#ifdef _WIN32
                    const bool wouldBlock = result < 0
                        && WSAGetLastError() == WSAEWOULDBLOCK;
#else
                    const bool wouldBlock = result < 0
                        && (errno == EAGAIN || errno == EWOULDBLOCK);
#endif
                    if (result < 0 && !wouldBlock) {
                        error = socket_error_text(socket_error());
                        return false;
                    }
                    if (!deadline.tick(cancelled, userData, error)) return false;
                    const int waited = wait_socket(socket, true, 100);
                    if (waited < 0) {
                        error = socket_error_text(socket_error());
                        return false;
                    }
                }
                return true;
            }
            return tls_write_all(ssl, socket, data, length, deadline, cancelled,
                                 userData, error);
        };

        auto read_some = [&](char* data, int capacity, bool& wasAborted) {
            if (ssl != nullptr)
                return tls_read_some(ssl, socket, data, capacity, deadline,
                                     cancelled, userData, error, wasAborted);
            while (true) {
#ifdef _WIN32
                const int result = recv(socket, data, capacity, 0);
                const bool wouldBlock = result < 0
                    && WSAGetLastError() == WSAEWOULDBLOCK;
#else
                const int result = static_cast<int>(read(socket, data, capacity));
                const bool wouldBlock = result < 0
                    && (errno == EAGAIN || errno == EWOULDBLOCK);
#endif
                if (result >= 0) return result;
                if (!wouldBlock) {
                    error = socket_error_text(socket_error());
                    return -1;
                }
                if (!deadline.tick(cancelled, userData, error)) {
                    wasAborted = true;
                    return -1;
                }
                const int waited = wait_socket(socket, false, 100);
                if (waited < 0) {
                    error = socket_error_text(socket_error());
                    return -1;
                }
            }
        };

        if (!write_all(head.data(), head.size())) break;
        if (request->body != nullptr && request->bodyLength > 0 &&
            !write_all(request->body, request->bodyLength))
            break;

        std::string headerText;
        headerText.reserve(8192);
        char buffer[16384];
        bool haveHeaders = false;
        while (!haveHeaders) {
            const int read = read_some(buffer, static_cast<int>(sizeof buffer),
                                       aborted);
            if (read <= 0) {
                if (read == 0) error = "connection closed before response";
                break;
            }
            bump();
            headerText.append(buffer, static_cast<size_t>(read));
            const size_t end = headerText.find("\r\n\r\n");
            if (end == std::string::npos) {
                if (headerText.size() > 256 * 1024) {
                    error = "response headers too large";
                    break;
                }
                continue;
            }
            haveHeaders = true;
            const std::string headers = headerText.substr(0, end);
            const size_t firstLineEnd = headers.find("\r\n");
            const std::string statusLine =
                firstLineEnd == std::string::npos
                    ? headers : headers.substr(0, firstLineEnd);
            const size_t space = statusLine.find(' ');
            if (space == std::string::npos) {
                error = "malformed HTTP status line";
                break;
            }
            status = std::atoi(statusLine.c_str() + space + 1);

            BodyReader body;
            body.onChunk = onChunk;
            body.userData = userData;
            bool chunked = false;
            long long contentLength = -1;
            size_t lineBegin = firstLineEnd == std::string::npos
                ? headers.size() : firstLineEnd + 2;
            while (lineBegin < headers.size()) {
                const size_t lineEnd = headers.find("\r\n", lineBegin);
                const std::string line = headers.substr(
                    lineBegin, lineEnd == std::string::npos
                                   ? std::string::npos : lineEnd - lineBegin);
                const size_t colon = line.find(':');
                if (colon != std::string::npos) {
                    const std::string name = lower_ascii(trim(line.substr(0, colon)));
                    const std::string value = trim(line.substr(colon + 1));
                    if (name == "transfer-encoding" &&
                        lower_ascii(value).find("chunked") != std::string::npos)
                        chunked = true;
                    else if (name == "content-length")
                        contentLength = std::atoll(value.c_str());
                }
                if (lineEnd == std::string::npos) break;
                lineBegin = lineEnd + 2;
            }
            body.mode = chunked ? BodyReader::Mode::Chunked
                : contentLength >= 0 ? BodyReader::Mode::Length
                                     : BodyReader::Mode::Close;
            body.remaining = contentLength;

            const size_t bodyStart = end + 4;
            if (bodyStart < headerText.size() &&
                !body.feed(headerText.data() + bodyStart,
                           headerText.size() - bodyStart)) {
                aborted = true;
                break;
            }

            while (!body.aborted && body.state != BodyReader::State::Done) {
                if (body.mode == BodyReader::Mode::Length && body.remaining == 0)
                    break;
                const int more = read_some(buffer,
                                           static_cast<int>(sizeof buffer),
                                           aborted);
                if (more < 0) break;
                if (more == 0) {
                    if (body.mode != BodyReader::Mode::Close)
                        error = "connection closed during response body";
                    break;
                }
                bump();
                if (!body.feed(buffer, static_cast<size_t>(more))) {
                    aborted = true;
                    break;
                }
            }
        }
    } while (false);

    if (ssl != nullptr) {
        SSL_shutdown(ssl);
        SSL_free(ssl);
    }
    dcad_close_socket(socket);

    resultOut->status = status;
    if (aborted || (cancelled != nullptr && cancelled(userData) != 0)) {
        resultOut->status = 0;
        resultOut->error = copy_error("cancelled");
    } else if (error.size()) {
        resultOut->status = 0;
        resultOut->error = copy_error(error.c_str());
    } else if (status < 200 || status >= 300) {
        const std::string text = "HTTP " + std::to_string(status);
        resultOut->error = copy_error(text.c_str());
    }
    return 0;
}

extern "C" void dcad_http_free_result(DcadHttpResult* result) {
    if (result == nullptr) return;
    std::free(result->error);
    result->error = nullptr;
    result->status = 0;
}
