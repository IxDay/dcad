/**
 * Agent configuration for the embedded Big Pickle client.
 *
 * Config lives beside the project transcript in `<project>/.dcad/config.toml`.
 * The installed OpenCode CLI's auth store is deliberately not read. Free Big
 * Pickle requests use the same public API key OpenCode uses; a real key can be
 * saved with `/auth` or supplied through the environment overrides.
 */
module gui.agentcore.credentials;

import std.algorithm.searching : countUntil;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, remove, rename, write;
import std.path : dirName;
import std.process : environment;
import std.array : join;
import std.string : strip, splitLines;
import gui.agentcore.llm : bigPickleModel;
import gui.agentcore.paths : agentConfigPath;

enum defaultAgentBaseURL = "https://opencode.ai/inference/openai/v1";

/// OpenCode enables free `opencode/*` models with this literal key when no
/// account is connected. The inference service uses it as a public client
/// identifier; it is not a secret.
enum publicAgentAPIKey = "public";

struct AgentCredential
{
    string apiKey = publicAgentAPIKey;
    string baseURL = defaultAgentBaseURL;
    string model = bigPickleModel;

    /// OpenCode Console tokens from the device login (`/login`). When present
    /// the access token is the inference bearer; `apiKey` stays the manual-key
    /// fallback and the `public` free-tier default.
    string accessToken;
    string refreshToken;
    long expiresAt;
    string orgID;

    /// Maximum model/tool rounds per prompt. Zero keeps the runner default.
    size_t maxSteps;

    bool hasKey() const @property
    {
        return bearerToken.length != 0;
    }

    bool usesOAuth() const @property
    {
        return accessToken.length != 0;
    }

    string bearerToken() const @property
    {
        return accessToken.length ? accessToken : apiKey;
    }

    /// True when the access token is missing, expired, or about to expire.
    bool needsRefresh(long now) const @property
    {
        return accessToken.length != 0 && refreshToken.length != 0
            && (expiresAt <= 0 || now >= expiresAt - 60);
    }
}

final class AgentCredentials
{
    AgentCredential load(string projectRoot = "")
    {
        AgentCredential result;
        auto path = agentConfigPath(projectRoot);
        if (exists(path))
        {
            try
            {
                foreach (raw; splitLines(readText(path)))
                {
                    auto line = strip(raw);
                    if (!line.length || line[0] == '#') continue;
                    auto equal = countUntil(line, '=');
                    if (equal < 0) continue;
                    auto key = strip(line[0 .. equal]);
                    auto value = unquoteToml(strip(line[equal + 1 .. $]));
                    switch (key)
                    {
                        case "api_key":
                            if (value.length) result.apiKey = value;
                            break;
                        case "base_url":
                            if (value.length) result.baseURL = value;
                            break;
                        case "model":
                            if (value.length) result.model = value;
                            break;
                        case "access_token":
                            result.accessToken = value;
                            break;
                        case "refresh_token":
                            result.refreshToken = value;
                            break;
                        case "expires_at":
                            try
                                result.expiresAt = to!long(value);
                            catch (Exception)
                                result.expiresAt = 0;
                            break;
                        case "org_id":
                            result.orgID = value;
                            break;
                        case "max_steps":
                            try
                                result.maxSteps = to!size_t(value);
                            catch (Exception)
                                result.maxSteps = 0;
                            break;
                        default:
                            break;
                    }
                }
            }
            catch (Exception)
            {
                // A corrupt local config behaves like the free default.
            }
        }

        auto envKey = environment.get("DCAD_AGENT_API_KEY", "");
        if (envKey.length)
        {
            // An explicit key wins over a saved console login.
            result.apiKey = envKey;
            result.accessToken = null;
            result.refreshToken = null;
            result.expiresAt = 0;
            result.orgID = null;
        }
        auto envURL = environment.get("DCAD_AGENT_BASE_URL", "");
        if (envURL.length) result.baseURL = envURL;
        auto envModel = environment.get("DCAD_AGENT_MODEL", "");
        if (envModel.length) result.model = envModel;
        auto envSteps = environment.get("DCAD_AGENT_MAX_STEPS", "");
        if (envSteps.length)
        {
            try
                result.maxSteps = to!size_t(envSteps);
            catch (Exception)
                result.maxSteps = 0;
        }
        if (!result.apiKey.length) result.apiKey = publicAgentAPIKey;
        if (!result.baseURL.length) result.baseURL = defaultAgentBaseURL;
        if (!result.model.length) result.model = bigPickleModel;
        return result;
    }

    void save(AgentCredential credential, string projectRoot = "")
    {
        auto path = agentConfigPath(projectRoot);
        mkdirRecurse(dirName(path));

        // The same file also stores project metadata. Replace only the agent
        // keys so `/auth` and `/models` cannot erase `name`, `entry` or
        // comments.
        string[] kept;
        if (exists(path))
        {
            try
            {
                foreach (raw; splitLines(readText(path)))
                {
                    auto line = strip(raw);
                    auto equal = countUntil(line, '=');
                    if (equal >= 0)
                    {
                        auto key = strip(line[0 .. equal]);
                        if (key == "api_key" || key == "base_url" ||
                            key == "model" || key == "access_token" ||
                            key == "refresh_token" || key == "expires_at" ||
                            key == "org_id")
                            continue;
                    }
                    kept ~= raw;
                }
            }
            catch (Exception)
            {
                // A corrupt config is replaced with a fresh one.
                kept = null;
            }
        }
        string text = kept.length
            ? kept.join("\n") ~ "\n"
            : "# dcad project configuration\n";
        text ~= "api_key = " ~ quoteToml(credential.apiKey.length
                                         ? credential.apiKey
                                         : publicAgentAPIKey) ~ "\n"
             ~ "base_url = " ~ quoteToml(credential.baseURL.length
                                         ? credential.baseURL
                                         : defaultAgentBaseURL) ~ "\n"
             ~ "model = " ~ quoteToml(credential.model.length
                                      ? credential.model
                                      : bigPickleModel) ~ "\n";
        if (credential.accessToken.length)
            text ~= "access_token = " ~ quoteToml(credential.accessToken) ~ "\n";
        if (credential.refreshToken.length)
            text ~= "refresh_token = " ~ quoteToml(credential.refreshToken) ~ "\n";
        if (credential.expiresAt > 0)
            text ~= "expires_at = " ~ quoteToml(credential.expiresAt.to!string) ~ "\n";
        if (credential.orgID.length)
            text ~= "org_id = " ~ quoteToml(credential.orgID) ~ "\n";

        auto temporary = path ~ ".tmp";
        write(temporary, text);
        if (exists(path)) remove(path);
        rename(temporary, path);
    }

    /// Persist tokens from the device login. The manual key and endpoint are
    /// left untouched so `/logout` can fall back to them.
    void saveOAuth(string accessToken, string refreshToken, long expiresAt,
                   string orgID, string projectRoot = "")
    {
        auto credential = load(projectRoot);
        credential.accessToken = accessToken;
        credential.refreshToken = refreshToken;
        credential.expiresAt = expiresAt;
        credential.orgID = orgID;
        save(credential, projectRoot);
    }

    /// Forget the console login; the saved manual key (or `public`) remains.
    void clearOAuth(string projectRoot = "")
    {
        auto credential = load(projectRoot);
        credential.accessToken = null;
        credential.refreshToken = null;
        credential.expiresAt = 0;
        credential.orgID = null;
        save(credential, projectRoot);
    }

private:
    static string unquoteToml(string value)
    {
        if (value.length < 2 || value[0] != '"' || value[$-1] != '"')
            return value;
        auto inner = value[1 .. $-1];
        string result;
        for (size_t i = 0; i < inner.length; ++i)
        {
            if (inner[i] != '\\' || i + 1 == inner.length)
            {
                result ~= inner[i];
                continue;
            }
            ++i;
            switch (inner[i])
            {
                case 'n': result ~= '\n'; break;
                case 't': result ~= '\t'; break;
                case 'r': result ~= '\r'; break;
                case '"': result ~= '"'; break;
                case '\\': result ~= '\\'; break;
                default:  result ~= inner[i]; break;
            }
        }
        return result;
    }

    static string quoteToml(string value)
    {
        string result = "\"";
        foreach (char c; value)
        {
            switch (c)
            {
                case '\n': result ~= "\\n"; break;
                case '\t': result ~= "\\t"; break;
                case '\r': result ~= "\\r"; break;
                case '"':  result ~= "\\\""; break;
                case '\\': result ~= "\\\\"; break;
                default:   result ~= c; break;
            }
        }
        return result ~ "\"";
    }
}
