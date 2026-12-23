-- commit-msg.nvim
-- Generates a Conventional Commits draft from the staged diff via the Anthropic API.

local M = {}

local DEFAULT_SYSTEM_PROMPT = table.concat({
    "You write a git commit message for the staged changes.",
    "",
    "First work out the single purpose of the change: what problem it solves",
    "or what it makes possible, and what was wrong or missing before. The",
    "diff shows how the code changed; the message must say why. Recent",
    "commits, when given, show the project's conventions and may explain",
    "the change; still describe only the staged change. An author's note,",
    "when given, states the intent: build the message around it, in English",
    "even if the note is in another language.",
    "",
    'Format: Conventional Commits, "<type>(<scope>): <subject>".',
    "- type: feat, fix, docs, style, refactor, perf, test, build, ci, chore,",
    "  revert.",
    "- scope: optional; reuse a scope from the recent commits when one fits,",
    '  use "*" when the change spans many areas.',
    "- subject: imperative, lowercase start, no trailing period, at most 72",
    "  characters. Name the purpose, not the edited files or functions.",
    "- body: optional, after a blank line. One or two short paragraphs of",
    "  prose: the motivation and how it differs from the previous behavior.",
    "  No list of edited files or lines. Leave the body out when the subject",
    "  says everything.",
    "- Plain text, not Markdown.",
    "",
    "Do not invent a motivation the provided context does not support.",
    "Output only the commit message.",
}, "\n")

--- @class CommitMsgOpts
--- @field auto boolean|nil             Auto-generate on FileType gitcommit (default: true). Set false to use only :CommitMsgGen.
--- @field api_url string|nil           Anthropic API endpoint (default: messages endpoint).
--- @field api_key_env string[]|string|nil  Env var name(s) to look up the API key. First non-empty wins.
--- @field model string|nil             Model id (default: claude-haiku-5-5).
--- @field max_tokens integer|nil       Output cap (default: 4096).
--- @field timeout_ms integer|nil       Hard cap on the curl call (default: 35000).
--- @field system_prompt string|nil     System prompt override.
--- @field prompt_extra string|nil      Appended to system_prompt with a blank line separator. Use for project conventions without rewriting the default prompt.
--- @field thinking table|nil           { budget_tokens = N } to enable extended thinking on models that take a budget, such as Haiku 4.5; current models think on their own and reject it. nil = not sent.
--- @field effort string|nil            "low", "medium", "high", "xhigh" or "max", sent as output_config.effort: how much the model thinks. nil = the model's default.
--- @field should_generate fun(buf:integer):boolean|nil  Predicate gating auto-generation; return false to skip.
--- @field notify_usage boolean|nil     Notify model id and token usage on success (default: false).
--- @field max_diff_bytes integer|nil   Truncate the diff before sending if it exceeds this many bytes. 0 or nil disables.
--- @field secret_scan "warn"|"abort"|false|nil  Pre-flight scan for common credential patterns. "warn" notifies and sends, "abort" blocks the request, false skips the scan (default: "warn").
--- @field include_paths boolean|nil   Prepend the list of changed paths to the user message so the model can pick a better scope (default: true).
--- @field context table|false|nil     History sent after the diff: subjects of the last `log` commits, full messages of the last `file_log` commits that changed the same files, and the branch name if `branch`. false sends none (default: { log = 15, file_log = 5, branch = true }).
--- @field cache boolean|nil           Cache responses keyed by (model + system + user message) under stdpath('cache'). :CommitMsgGen! bypasses lookup (default: true).
--- @field preview boolean|nil         Show the generated message in a floating window with accept/regenerate/cancel instead of inserting immediately (default: false).

--- @type CommitMsgOpts
local defaults = {
    auto = true,
    api_url = "https://api.anthropic.com/v1/messages",
    api_key_env = { "ANTHROPIC_API_KEY_COMMIT_MSG", "ANTHROPIC_API_KEY" },
    model = "claude-haiku-5-5",
    max_tokens = 4096,
    timeout_ms = 35000,
    system_prompt = DEFAULT_SYSTEM_PROMPT,
    prompt_extra = nil,
    thinking = nil,
    effort = nil,
    should_generate = nil,
    notify_usage = false,
    max_diff_bytes = 200000,
    secret_scan = "warn",
    include_paths = true,
    context = { log = 15, file_log = 5, branch = true },
    cache = true,
    preview = false,
}

local SECRET_PATTERNS = {
    -- Real AWS Access Key IDs are AKIA + exactly 16 uppercase alphanumerics.
    -- Using string.rep keeps the pattern readable; Lua has no {16} quantifier.
    { "AWS access key", "AKIA" .. string.rep("[0-9A-Z]", 16) },
    { "Anthropic API key", "sk%-ant%-[%w_%-]+" },
    { "Google API key", "AIza[%w_%-]+" },
    { "GitHub token", "gh[pousr]_[%w]+" },
    { "Slack token", "xox[abprs]%-[%w_%-]+" },
    { "private key block", "%-%-%-%-%-BEGIN [%w ]+PRIVATE KEY" },
}

local function scan_for_secrets(diff)
    local hits = {}
    for _, p in ipairs(SECRET_PATTERNS) do
        if diff:find(p[2]) then
            table.insert(hits, p[1])
        end
    end
    return hits
end

local function cache_dir()
    local dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "commit-msg")
    vim.fn.mkdir(dir, "p")
    return dir
end

local function cache_lookup(key)
    local path = vim.fs.joinpath(cache_dir(), key)
    if vim.fn.filereadable(path) == 0 then
        return nil
    end
    local ok, data = pcall(vim.fn.readfile, path, "b")
    if not ok then
        return nil
    end
    return table.concat(data, "\n")
end

local function cache_store(key, text)
    local path = vim.fs.joinpath(cache_dir(), key)
    local tmp = path .. ".tmp"
    local ok = pcall(vim.fn.writefile, vim.split(text, "\n", { plain = true }), tmp, "b")
    if not ok then
        return
    end
    local renamed_ok, renamed = pcall(vim.uv.fs_rename, tmp, path)
    if not renamed_ok or not renamed then
        pcall(vim.uv.fs_unlink, tmp)
    end
end

--- Decode the basic escape sequences git emits in quoted paths
--- ("\\\\", "\\\"", "\\t", "\\n", "\\NNN" octal). Good enough for the
--- common cases (spaces, UTF-8 bytes); does not handle escaped quotes
--- inside the path itself.
local function unescape_git_path(s)
    s = s:gsub("\\([0-3][0-7][0-7])", function(o)
        return string.char(tonumber(o, 8))
    end)
    s = s:gsub("\\(.)", function(c)
        if c == "t" then
            return "\t"
        elseif c == "n" then
            return "\n"
        elseif c == "r" then
            return "\r"
        end
        return c
    end)
    return s
end

--- Extract the b-side file paths from a unified diff header sequence.
--- Supports both unquoted (`diff --git a/foo b/foo`) and quoted
--- (`diff --git "a/foo bar" "b/foo bar"`) forms, and the
--- `Submodule <path> <range>:` lines of `--submodule=log`.
local function extract_paths(diff)
    local paths, seen = {}, {}
    for line in (diff .. "\n"):gmatch("[^\n]+") do
        local path = line:match('^diff %-%-git "a/.-" "b/(.-)"$')
        if path then
            path = unescape_git_path(path)
        else
            path = line:match("^diff %-%-git a/%S+ b/(%S+)$")
                or line:match("^Submodule (%S+) %x+%.%.%.?%x+")
        end
        if path and not seen[path] then
            seen[path] = true
            table.insert(paths, path)
        end
    end
    return paths
end

--- @type CommitMsgOpts
local config = vim.deepcopy(defaults)

--- Per-buffer state. Fields are nil when unused:
---   sys           : SystemObj of the in-flight curl request
---   header_file   : path to the chmod-600 tmp file holding x-api-key
---   spinner_timer : uv_timer animating the spinner overlay
---   preview       : { win, buf } of the open floating preview
---   note          : author's note left in the buffer until the message replaces it
---   last_text     : message inserted last, so a regenerate does not take it for a note
local state = {}

local function get_state(buf)
    state[buf] = state[buf] or {}
    return state[buf]
end

--- Dedicated namespace for the "generating..." spinner overlay.
local ns = vim.api.nvim_create_namespace("commit_msg_spinner")

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPINNER_INTERVAL_MS = 100

local function notify(msg, level)
    vim.notify("commit-msg: " .. msg, level or vim.log.levels.WARN)
end

local function resolve_api_key()
    local names = config.api_key_env
    if type(names) == "string" then
        names = { names }
    end
    for _, name in ipairs(names or {}) do
        local v = vim.env[name]
        if v and v ~= "" then
            return v, name
        end
    end
    return nil, nil
end

--- Write the x-api-key header to a chmod-600 temp file so that the
--- key never appears in argv (which is visible to other local users
--- via ps / /proc/<pid>/cmdline). curl reads the header back via
--- `-H @<file>` (supported since curl 7.55).
local function write_header_file(api_key)
    if api_key:find("[\n\r]") then
        return nil, "API key must not contain newlines"
    end
    local path = vim.fn.tempname()
    local fd, oerr = vim.uv.fs_open(path, "w", tonumber("600", 8))
    if not fd then
        return nil, oerr or "fs_open failed"
    end
    local content = "x-api-key: " .. api_key .. "\n"
    local ok, werr = pcall(vim.uv.fs_write, fd, content, 0)
    vim.uv.fs_close(fd)
    if not ok then
        pcall(vim.uv.fs_unlink, path)
        return nil, tostring(werr)
    end
    return path, nil
end

local function unlink_safe(path)
    if path then
        pcall(vim.uv.fs_unlink, path)
    end
end

local function parse_response(stdout)
    local ok, decoded = pcall(vim.json.decode, stdout)
    if not ok or type(decoded) ~= "table" then
        return nil, "could not parse API JSON:\n" .. (stdout or "")
    end
    if decoded.error then
        local e = decoded.error
        return nil, "API error: " .. tostring(e.message or e.type or "unknown")
    end
    -- A cut or refused reply can still carry text, such as a bare "feat(";
    -- inserting it would pass a fragment off as a whole message.
    if decoded.stop_reason == "max_tokens" then
        return nil, "reply cut at max_tokens; raise max_tokens"
    end
    if decoded.stop_reason == "refusal" then
        return nil, "the model refused the request"
    end
    local content = decoded.content
    if type(content) ~= "table" then
        return nil, "unexpected API response shape"
    end
    -- With extended thinking enabled the response may contain thinking blocks
    -- before the text block; concatenate every non-empty 'text' block so that
    -- a multi-block reply (rare, but possible) isn't truncated to the first one.
    local parts = {}
    for _, block in ipairs(content) do
        if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
            if block.text ~= "" then
                table.insert(parts, block.text)
            end
        end
    end
    if #parts == 0 then
        return nil, "API returned no text block"
    end
    return {
        text = table.concat(parts, "\n\n"),
        model = decoded.model,
        usage = decoded.usage,
    },
        nil
end

--- Find the first line that looks like the start of the git commit template.
--- Strong signatures match the standard English templates; the fallback
--- catches a run of three or more consecutive '#' lines, which holds for
--- localized templates too. Returns 1-based line index or nil.
local function find_template_start(lines)
    for i, line in ipairs(lines) do
        if
            line:match("^#%s*Please enter")
            or line:match("^#%s*On branch ")
            or line:match("^#%s*HEAD detached")
            or line:match("^#%s*-+%s*>8")
        then
            return i
        end
    end

    local run, run_start = 0, nil
    for i, line in ipairs(lines) do
        if line:match("^#") then
            if run == 0 then
                run_start = i
            end
            run = run + 1
            if run >= 3 then
                return run_start
            end
        else
            run, run_start = 0, nil
        end
    end
    return nil
end

--- Drop existing draft lines above the git-template comments. If no
--- template is detected (rare for a real gitcommit buffer), clear the
--- whole buffer so :CommitMsgGen still starts from a clean slate.
local function wipe_draft(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local start = find_template_start(lines)
    local cut = start and (start - 1) or #lines
    if cut > 0 then
        vim.api.nvim_buf_set_lines(buf, 0, cut, false, {})
    end
    -- Keep an empty first line so the spinner anchors there, not on a template comment.
    local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    if first == nil or first ~= "" then
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "" })
    end
end

--- Text the author typed above the git template: the intent behind the
--- change, often in their own language. Comment lines and the draft the
--- plugin inserted last time do not count. Returns nil when there is none.
local function read_note(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local stop = (find_template_start(lines) or (#lines + 1)) - 1
    local kept = {}
    for i = 1, stop do
        if not lines[i]:match("^#") then
            table.insert(kept, lines[i])
        end
    end
    local note = vim.trim(table.concat(kept, "\n"))
    local s = state[buf]
    if note == "" or (s and note == s.last_text) then
        return nil
    end
    return note
end

local function stop_spinner_timer(buf)
    local s = state[buf]
    if not s or not s.spinner_timer then
        return
    end
    local timer = s.spinner_timer
    s.spinner_timer = nil
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
end

local function show_placeholder(buf)
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    stop_spinner_timer(buf)

    local s = get_state(buf)
    local timer
    local frame = 1
    local function render()
        -- Identity check: a tick scheduled before stop_spinner_timer ran could
        -- otherwise re-create the extmark right after clear_placeholder wiped
        -- the namespace, leaving the spinner on screen forever.
        local cur = state[buf]
        if not vim.api.nvim_buf_is_valid(buf) or not cur or cur.spinner_timer ~= timer then
            return
        end
        local label = SPINNER_FRAMES[frame] .. " generating commit message..."
        vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {
            id = 1,
            virt_text = { { label, "DiagnosticHint" } },
            virt_text_pos = "eol",
            hl_mode = "combine",
        })
        frame = frame % #SPINNER_FRAMES + 1
    end

    timer = vim.uv.new_timer()
    if not timer then
        return
    end
    s.spinner_timer = timer
    render()
    timer:start(SPINNER_INTERVAL_MS, SPINNER_INTERVAL_MS, vim.schedule_wrap(render))
end

local function clear_placeholder(buf)
    stop_spinner_timer(buf)
    if not vim.api.nvim_buf_is_valid(buf) then
        return false
    end
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    return true
end

--- Remove any "# commit-msg failed:" blocks left above the git template
--- from previous failed attempts so that retries don't pile them up.
local function strip_failed_blocks(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local template_start = find_template_start(lines) or (#lines + 1)

    local kept = {}
    local i = 1
    while i < template_start do
        if lines[i] == "# commit-msg failed:" then
            i = i + 1
            while i < template_start and lines[i]:match("^#") do
                local at_end = lines[i]
                    == "# Write the message manually, or retry with :CommitMsgGen."
                i = i + 1
                if at_end then
                    break
                end
            end
        else
            table.insert(kept, lines[i])
            i = i + 1
        end
    end
    for j = template_start, #lines do
        table.insert(kept, lines[j])
    end
    if #kept ~= #lines then
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, kept)
    end
end

local function fail(buf, msg)
    notify(msg, vim.log.levels.ERROR)
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    strip_failed_blocks(buf)
    local lines = { "# commit-msg failed:" }
    for _, l in ipairs(vim.split(msg, "\n", { plain = true })) do
        table.insert(lines, "# " .. l)
    end
    table.insert(lines, "# Write the message manually, or retry with :CommitMsgGen.")
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, lines)
end

--- @return boolean killed
local function cancel_request(buf, silent)
    local s = state[buf]
    if not s or not s.sys then
        if not silent then
            notify("nothing to cancel")
        end
        return false
    end
    local sys, header_file = s.sys, s.header_file
    s.sys = nil
    s.header_file = nil
    pcall(function()
        sys:kill(15)
    end)
    unlink_safe(header_file)
    clear_placeholder(buf)
    return true
end

local function insert_message(buf, text)
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    local s = get_state(buf)
    if s.note then
        -- The note stayed in place during the request; the message replaces it.
        wipe_draft(buf)
        s.note = nil
    end
    s.last_text = vim.trim(text)
    local lines = vim.split(text, "\n", { plain = true })
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, lines)
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 then
        vim.api.nvim_win_set_cursor(win, { 1, #(lines[1] or "") })
    end
end

local function close_preview(main_buf)
    local s = state[main_buf]
    if not s or not s.preview then
        return
    end
    local p = s.preview
    s.preview = nil
    if p.win and vim.api.nvim_win_is_valid(p.win) then
        vim.api.nvim_win_close(p.win, true)
    end
    if p.buf and vim.api.nvim_buf_is_valid(p.buf) then
        vim.api.nvim_buf_delete(p.buf, { force = true })
    end
end

local function show_preview(main_buf, text, on_accept, on_regenerate)
    close_preview(main_buf)

    local lines = vim.split(text, "\n", { plain = true })
    local pbuf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, lines)
    vim.b[pbuf].commit_msg_skip = true
    vim.bo[pbuf].filetype = "gitcommit"

    local width = math.max(60, math.min(100, vim.o.columns - 10))
    local height = math.max(5, math.min(20, #lines + 2))
    local pwin = vim.api.nvim_open_win(pbuf, true, {
        relative = "editor",
        width = width,
        height = height,
        col = math.floor((vim.o.columns - width) / 2),
        row = math.floor((vim.o.lines - height) / 2),
        style = "minimal",
        border = "rounded",
        title = " commit-msg preview ",
        title_pos = "center",
        footer = " [<CR>/a] accept  [r] regenerate  [q/<Esc>] cancel ",
        footer_pos = "center",
    })

    get_state(main_buf).preview = { win = pwin, buf = pbuf }

    local function accept()
        if not (pbuf and vim.api.nvim_buf_is_valid(pbuf)) then
            return
        end
        local edited = table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), "\n")
        close_preview(main_buf)
        on_accept(edited)
    end

    local function map(lhs, rhs)
        vim.keymap.set("n", lhs, rhs, { buffer = pbuf, nowait = true, silent = true })
    end
    map("a", accept)
    map("<CR>", accept)
    map("r", function()
        close_preview(main_buf)
        on_regenerate()
    end)
    map("q", function()
        close_preview(main_buf)
    end)
    map("<Esc>", function()
        close_preview(main_buf)
    end)
end

--- Rewrap the body of a message at `width` columns: models often put a
--- whole paragraph on one line, whatever the prompt asks. A paragraph or a
--- list item is joined and wrapped again, with the continuation lines of an
--- item indented under its text. The subject, code lines and any paragraph
--- or item that already fits stay as they are, so a footer such as
--- "Closes #12" is not glued to the line next to it.
local function wrap_body(text, width)
    local lines = vim.split(text, "\n", { plain = true })
    local out = { lines[1] }
    local item -- paragraph or list item being collected: lines, marker, indent

    local function flush()
        if not item then
            return
        end
        local fits = true
        for _, line in ipairs(item.lines) do
            fits = fits and vim.api.nvim_strwidth(line) <= width
        end
        if fits then
            vim.list_extend(out, item.lines)
        else
            local joined = table.concat(item.lines, " "):sub(#item.marker + 1)
            local words = vim.split(vim.trim(joined), "%s+")
            local line = item.marker .. words[1]
            for i = 2, #words do
                if vim.api.nvim_strwidth(line .. " " .. words[i]) > width then
                    table.insert(out, line)
                    line = item.indent .. words[i]
                else
                    line = line .. " " .. words[i]
                end
            end
            table.insert(out, line)
        end
        item = nil
    end

    for i = 2, #lines do
        local line = lines[i]
        local marker = line:match("^%s*[-*+] ") or line:match("^%s*%d+[.)] ")
        local in_list = item and item.marker ~= ""
        if not line:find("%S") then
            flush()
            table.insert(out, "")
        elseif marker then
            flush()
            item = { lines = { line }, marker = marker, indent = string.rep(" ", #marker) }
        elseif not in_list and (line:find("^    ") or line:find("^\t")) then
            flush()
            table.insert(out, line)
        elseif item then
            table.insert(item.lines, line)
        else
            item = { lines = { line }, marker = "", indent = "" }
        end
    end
    flush()
    return table.concat(out, "\n")
end

local function present_message(buf, text)
    local width = vim.bo[buf].textwidth
    text = wrap_body(text, width > 0 and width or 72)
    if config.preview then
        show_preview(buf, text, function(final)
            insert_message(buf, final)
        end, function()
            M.generate(buf, { force = true, no_cache = true })
        end)
    else
        insert_message(buf, text)
    end
end

--- Run secret_scan and truncate the diff per max_diff_bytes.
--- Returns the (possibly truncated) diff, or nil if the caller should
--- abort (secret_scan == "abort" with a hit).
local function preprocess_diff(diff)
    if config.secret_scan then
        local hits = scan_for_secrets(diff)
        if #hits > 0 then
            local list = table.concat(hits, ", ")
            if config.secret_scan == "abort" then
                notify(
                    "aborting: possible secrets in diff ("
                        .. list
                        .. "); set secret_scan=false to override",
                    vim.log.levels.ERROR
                )
                return nil
            end
            notify(
                "possible secrets in diff ("
                    .. list
                    .. "); sending anyway (set secret_scan=false to silence)",
                vim.log.levels.WARN
            )
        end
    end

    local limit = config.max_diff_bytes
    if type(limit) == "number" and limit > 0 and #diff > limit then
        notify(
            string.format("diff is %d bytes, truncating to %d", #diff, limit),
            vim.log.levels.INFO
        )
        diff = diff:sub(1, limit) .. "\n\n[... diff truncated]"
    end

    return diff
end

--- Compose the final system and user messages, plus the cache key.
local function build_messages(diff, context, note)
    local system = config.system_prompt or ""
    if type(config.prompt_extra) == "string" and config.prompt_extra ~= "" then
        system = system .. "\n\n" .. config.prompt_extra
    end

    local user_msg = "Here is the staged diff:\n\n" .. diff
    if config.include_paths then
        local paths = extract_paths(diff)
        if #paths > 0 then
            user_msg = "Changed files:\n" .. table.concat(paths, "\n") .. "\n\n" .. user_msg
        end
    end
    if context ~= "" then
        user_msg = user_msg .. "\n\n" .. context
    end
    if note then
        user_msg = user_msg .. "\n\nAuthor's note on the intent:\n" .. note
    end

    local cache_key = vim.fn.sha256(table.concat({
        config.model,
        tostring(config.max_tokens),
        vim.json.encode(config.thinking or vim.NIL),
        tostring(config.effort),
        system,
        user_msg,
    }, "|"))

    return system, user_msg, cache_key
end

local function build_payload(system, user_msg)
    local payload = {
        model = config.model,
        max_tokens = config.max_tokens,
        system = system,
        messages = { { role = "user", content = user_msg } },
    }
    if type(config.thinking) == "table" then
        payload.thinking = vim.tbl_extend("keep", config.thinking, { type = "enabled" })
    end
    if config.effort then
        payload.output_config = { effort = config.effort }
    end
    return payload
end

local function handle_response(buf, res, cache_key)
    if res.code == nil then
        fail(buf, "request timed out (no response)")
        return
    end
    if res.code ~= 0 then
        local detail = (res.stderr ~= nil and res.stderr ~= "") and res.stderr
            or ("curl exited with code " .. tostring(res.code))
        fail(buf, detail)
        return
    end

    local info, perr = parse_response(res.stdout or "")
    if not info then
        fail(buf, perr)
        return
    end

    local text = info.text:gsub("```%w*\n?", ""):gsub("^%s+", ""):gsub("\n+$", "")
    if config.cache then
        cache_store(cache_key, text)
    end
    present_message(buf, text)

    if config.notify_usage and info.usage then
        notify(
            string.format(
                "%s | in=%s out=%s",
                info.model or config.model,
                tostring(info.usage.input_tokens or "?"),
                tostring(info.usage.output_tokens or "?")
            ),
            vim.log.levels.INFO
        )
    end
end

--- Fire the curl request and wire up its callback. Caller owns the
--- placeholder lifetime (already shown, will be cleared in the callback).
local function dispatch_request(buf, api_key, body, cache_key)
    local header_file, herr = write_header_file(api_key)
    if not header_file then
        notify("failed to write header file: " .. tostring(herr), vim.log.levels.ERROR)
        return
    end

    show_placeholder(buf)

    -- curl finishes a bit earlier than vim.system, so curl's own error wins on TLE.
    local curl_timeout = math.max(5, math.floor(config.timeout_ms / 1000) - 5)

    local sys
    local ok, err_or_sys = pcall(vim.system, {
        "curl",
        "-s",
        "--max-time",
        tostring(curl_timeout),
        config.api_url,
        "-H",
        "content-type: application/json",
        "-H",
        "@" .. header_file,
        "-H",
        "anthropic-version: 2023-06-01",
        "-d",
        "@-",
    }, { text = true, stdin = body, timeout = config.timeout_ms }, function(res)
        unlink_safe(header_file)
        vim.schedule(function()
            local s = state[buf]
            if not s or s.sys ~= sys then
                -- cancelled or superseded by a newer request
                return
            end
            s.sys = nil
            s.header_file = nil
            if not clear_placeholder(buf) then
                return
            end
            handle_response(buf, res, cache_key)
        end)
    end)

    if not ok then
        unlink_safe(header_file)
        vim.schedule(function()
            clear_placeholder(buf)
            fail(buf, "failed to start curl:\n" .. tostring(err_or_sys))
        end)
        return
    end

    sys = err_or_sys
    local s = get_state(buf)
    s.sys = sys
    s.header_file = header_file
end

local function send_request(buf, api_key, diff, req_opts)
    req_opts = req_opts or {}
    cancel_request(buf, true)
    close_preview(buf)

    diff = preprocess_diff(diff)
    if not diff then
        return
    end

    local system, user_msg, cache_key = build_messages(diff, req_opts.context or "", req_opts.note)

    if config.cache and not req_opts.no_cache then
        local hit = cache_lookup(cache_key)
        if hit then
            present_message(buf, hit)
            notify("loaded from cache", vim.log.levels.INFO)
            return
        end
    end

    local body = vim.json.encode(build_payload(system, user_msg))
    dispatch_request(buf, api_key, body, cache_key)
end

--- Run git commands in cwd at once and pass their trimmed outputs, in
--- order, to on_done. A command that fails yields "".
local function git_outputs(cwd, commands, on_done)
    local outputs, pending = {}, #commands
    if pending == 0 then
        on_done(outputs)
        return
    end
    local function finish(i, text)
        outputs[i] = text
        pending = pending - 1
        if pending == 0 then
            on_done(outputs)
        end
    end
    for i, args in ipairs(commands) do
        local cmd = cwd and { "git", "-C", cwd } or { "git" }
        local ok = pcall(
            vim.system,
            vim.list_extend(cmd, args),
            { text = true },
            vim.schedule_wrap(function(res)
                finish(i, res.code == 0 and vim.trim(res.stdout or "") or "")
            end)
        )
        if not ok then
            finish(i, "")
        end
    end
end

--- Recent history and the branch name show the project's conventions and
--- often why a change was made, which the diff alone does not.
local function collect_context(cwd, paths, on_done)
    local ctx = type(config.context) == "table" and config.context or {}
    local titles, commands = {}, {}
    if (ctx.log or 0) > 0 then
        table.insert(titles, "Recent commits, newest first:")
        table.insert(commands, { "log", "-n", tostring(ctx.log), "--no-merges", "--format=%s" })
    end
    if (ctx.file_log or 0) > 0 and #paths > 0 then
        table.insert(titles, "Latest commits that changed the same files:")
        local args = { "log", "-n", tostring(ctx.file_log), "--no-merges" }
        vim.list_extend(args, { "--format=commit %h%n%B", "--" })
        table.insert(commands, vim.list_extend(args, paths))
    end
    if ctx.branch then
        table.insert(titles, "Branch:")
        table.insert(commands, { "branch", "--show-current" })
    end
    git_outputs(cwd, commands, function(outputs)
        local sections = {}
        for i, title in ipairs(titles) do
            if outputs[i] ~= "" then
                table.insert(sections, title .. "\n" .. outputs[i])
            end
        end
        on_done(table.concat(sections, "\n\n"))
    end)
end

--- @param buf integer|nil
--- @param opts table|nil  { force = bool }
function M.generate(buf, opts)
    opts = opts or {}
    buf = buf or vim.api.nvim_get_current_buf()

    if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].filetype ~= "gitcommit" then
        notify("not a gitcommit buffer")
        return
    end

    local note
    if opts.force then
        note = read_note(buf)
        -- A note stays until the message replaces it, so a failed or
        -- cancelled request does not lose what the author typed.
        if not note then
            wipe_draft(buf)
        end
    else
        local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
        if first:find("%S") then
            return
        end
    end
    get_state(buf).note = note

    local api_key = resolve_api_key()
    if not api_key then
        local names = config.api_key_env
        if type(names) == "table" then
            names = table.concat(names, " or ")
        end
        notify("API key not set (expected env: " .. tostring(names) .. ")")
        return
    end
    if vim.fn.executable("curl") == 0 then
        notify("'curl' not found in PATH")
        return
    end

    local buf_name = vim.api.nvim_buf_get_name(buf)
    local cwd = buf_name ~= "" and vim.fs.dirname(buf_name) or nil
    local diff_cmd = { "git" }
    if cwd then
        table.insert(diff_cmd, "-C")
        table.insert(diff_cmd, cwd)
    end
    -- --submodule=log lists the commits a submodule bump brings in, where
    -- the default diff shows only two hashes.
    vim.list_extend(diff_cmd, { "diff", "--staged", "--submodule=log" })

    local ok, err = pcall(
        vim.system,
        diff_cmd,
        { text = true },
        vim.schedule_wrap(function(res)
            if not vim.api.nvim_buf_is_valid(buf) then
                return
            end
            if res.code ~= 0 then
                local detail = vim.trim(res.stderr or "")
                if detail == "" then
                    detail = "exit code " .. tostring(res.code)
                end
                notify("git diff --staged failed: " .. detail, vim.log.levels.ERROR)
                return
            end
            local diff = res.stdout or ""
            if diff == "" then
                return
            end
            collect_context(cwd, extract_paths(diff), function(context)
                if vim.api.nvim_buf_is_valid(buf) then
                    send_request(
                        buf,
                        api_key,
                        diff,
                        { no_cache = opts.no_cache, context = context, note = note }
                    )
                end
            end)
        end)
    )
    if not ok then
        notify("failed to start git: " .. tostring(err), vim.log.levels.ERROR)
    end
end

--- @param buf integer|nil
function M.cancel(buf)
    buf = buf or vim.api.nvim_get_current_buf()
    cancel_request(buf, false)
end

--- Read-only access to the current effective config (used by :checkhealth).
function M.get_config()
    return config
end

--- @param opts CommitMsgOpts|nil
function M.setup(opts)
    config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})

    local group = vim.api.nvim_create_augroup("commit_msg", { clear = true })
    if config.auto then
        vim.api.nvim_create_autocmd("FileType", {
            group = group,
            pattern = "gitcommit",
            callback = function(ev)
                if vim.b[ev.buf].commit_msg_skip then
                    return
                end
                if type(config.should_generate) == "function" then
                    local ok, allow = pcall(config.should_generate, ev.buf)
                    if not ok or allow == false then
                        return
                    end
                end
                M.generate(ev.buf)
            end,
        })
    end

    -- Free everything tied to a buffer that's going away in one shot.
    vim.api.nvim_create_autocmd("BufWipeout", {
        group = group,
        callback = function(ev)
            cancel_request(ev.buf, true)
            close_preview(ev.buf)
            stop_spinner_timer(ev.buf)
            state[ev.buf] = nil
        end,
    })
end

return M
