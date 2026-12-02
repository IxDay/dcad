/**
 * OpenCode Console device login.
 *
 * The official client signs in with an RFC 8628 device flow: request a code,
 * show it, then poll for an access token. dcad implements the same flow in D
 * and stores the tokens in its own project config, so it never reads the
 * installed client's auth store.
 */
module gui.agentcore.console_auth;

import std.conv : to;
import std.datetime.systime : Clock;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, startsWith, strip;

import gui.agentcore.transport : AgentHTTPRequest, AgentHTTPResult, AgentTransport;

/// Console API root used by the official client (`Vm` upstream).
enum consoleBaseURL = "https://opencode.ai/console";

/// Public native client id the official client uses for the device flow.
enum consoleClientID = "opencode-cli";

struct AgentDeviceCode
{
    string deviceCode;
    string userCode;
    string verificationURL;
    int expiresIn = 600;
    int interval = 5;
    bool valid;
}

struct AgentConsoleTokens
{
    string accessToken;
    string refreshToken;
    string orgID;
    long expiresAt;
    bool valid;
}

enum AgentTokenPoll
{
    pending,
    slowDown,
    success,
    failed,
}

struct AgentTokenPollResult
{
    AgentTokenPoll kind;
    AgentConsoleTokens tokens;
    string error;
}

/// Device-code client shared by the GUI worker and headless tests.
final class AgentConsoleAuth
{
    private AgentTransport transport;
    private string server;

    this(AgentTransport transport, string server = consoleBaseURL)
    {
        this.transport = transport;
        this.server = stripTrailingSlash(strip(server));
    }

    AgentDeviceCode startDevice(scope bool delegate() cancelled = null)
    {
        AgentDeviceCode result;
        int status;
        string error;
        auto root = post("/auth/device/code",
            requestBody([
                "client_id": JSONValue(consoleClientID),
                "supports_org_scope": JSONValue(true),
            ]), status, error, cancelled);
        if (root.type != JSONType.object) return result;

        result.deviceCode = stringField(root, "device_code");
        result.userCode = stringField(root, "user_code");
        result.verificationURL = resolveVerificationURL(
            stringField(root, "verification_uri_complete"), server);
        if (!result.verificationURL.length)
            result.verificationURL = resolveVerificationURL(
                stringField(root, "verification_uri"), server);
        result.expiresIn = cast(int) numberField(root, "expires_in", 600);
        result.interval = cast(int) numberField(root, "interval", 5);
        if (result.interval < 1) result.interval = 1;
        result.valid = result.deviceCode.length && result.userCode.length;
        return result;
    }

    AgentTokenPollResult poll(string deviceCode,
                              scope bool delegate() cancelled = null)
    {
        int status;
        string error;
        auto root = post("/auth/device/token",
            requestBody([
                "grant_type": JSONValue(
                    "urn:ietf:params:oauth:grant-type:device_code"),
                "device_code": JSONValue(deviceCode),
                "client_id": JSONValue(consoleClientID),
            ]), status, error, cancelled);
        return interpretToken(root, error);
    }

    AgentTokenPollResult refresh(string refreshToken,
                                 scope bool delegate() cancelled = null)
    {
        int status;
        string error;
        auto root = post("/auth/device/token",
            requestBody([
                "grant_type": JSONValue("refresh_token"),
                "refresh_token": JSONValue(refreshToken),
                "client_id": JSONValue(consoleClientID),
            ]), status, error, cancelled);
        return interpretToken(root, error);
    }

    private AgentTokenPollResult interpretToken(JSONValue root, string error)
    {
        AgentTokenPollResult result;
        if (root.type == JSONType.object)
        {
            auto access = stringField(root, "access_token");
            if (access.length)
            {
                result.kind = AgentTokenPoll.success;
                result.tokens.accessToken = access;
                result.tokens.refreshToken = stringField(root, "refresh_token");
                result.tokens.orgID = stringField(root, "org_id");
                result.tokens.expiresAt = Clock.currTime().toUnixTime()
                    + numberField(root, "expires_in", 3600);
                result.tokens.valid = true;
                return result;
            }

            auto kind = stringField(root, "error");
            if (kind == "authorization_pending")
            {
                result.kind = AgentTokenPoll.pending;
                return result;
            }
            if (kind == "slow_down")
            {
                result.kind = AgentTokenPoll.slowDown;
                return result;
            }
            auto description = stringField(root, "error_description");
            result.kind = AgentTokenPoll.failed;
            result.error = kind.length ? kind : "device authorization failed";
            if (description.length) result.error ~= ": " ~ description;
            return result;
        }

        result.kind = AgentTokenPoll.failed;
        result.error = error.length ? error : "device authorization failed";
        return result;
    }

    private JSONValue post(string path, JSONValue body, ref int status,
                           ref string error,
                           scope bool delegate() cancelled)
    {
        auto request = AgentHTTPRequest();
        request.url = server ~ path;
        request.headers["Content-Type"] = "application/json";
        request.headers["Accept"] = "application/json";
        request.headers["User-Agent"] = "dcad-agent";
        request.body = body.toString();
        request.timeoutSeconds = 30;

        string response;
        void collect(const(char)[] chunk) { response ~= chunk; }
        bool isCancelled() { return cancelled !is null && cancelled(); }

        auto result = transport.stream(request, &collect, &isCancelled);
        status = result.status;
        error = result.error;
        if (!response.length) return JSONValue.init;
        try
            return parseJSON(response);
        catch (Exception)
            return JSONValue.init;
    }
}

private JSONValue requestBody(JSONValue[string] fields)
{
    JSONValue[string] object;
    foreach (key, value; fields) object[key] = value;
    return JSONValue(object);
}

private string stringField(JSONValue value, string name)
{
    if (value.type != JSONType.object) return "";
    auto found = name in value.object;
    if (found is null || found.type != JSONType.string) return "";
    return found.str;
}

private long numberField(JSONValue value, string name, long fallback)
{
    if (value.type != JSONType.object) return fallback;
    auto found = name in value.object;
    if (found is null) return fallback;
    final switch (found.type)
    {
        case JSONType.integer: return found.integer;
        case JSONType.uinteger: return cast(long) found.uinteger;
        case JSONType.float_: return cast(long) found.floating;
        case JSONType.string:
            try
                return to!long(found.str);
            catch (Exception)
                return fallback;
        case JSONType.object:
        case JSONType.array:
        case JSONType.true_:
        case JSONType.false_:
        case JSONType.null_:
            return fallback;
    }
}

private string resolveVerificationURL(string raw, string server)
{
    raw = strip(raw);
    if (!raw.length) return "";
    if (raw.startsWith("http://") || raw.startsWith("https://")) return raw;

    // Device responses use a path relative to the site origin, e.g.
    // `/console/device?...`; the API root itself is `/console`.
    auto origin = server;
    immutable scheme = origin.indexOf("://");
    if (scheme >= 0)
    {
        immutable slash = origin[scheme + 3 .. $].indexOf('/');
        if (slash >= 0) origin = origin[0 .. scheme + 3 + slash];
    }
    if (raw.startsWith("/")) return origin ~ raw;
    return server ~ "/" ~ raw;
}

private string stripTrailingSlash(string value)
{
    while (value.length && value[$ - 1] == '/') value = value[0 .. $ - 1];
    return value;
}
