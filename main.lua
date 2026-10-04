-- quickchat: save custom chat messages, fire them off with a hotkey or
-- automatically on an in-game event (goal, demo, save, etc), instead of
-- typing them out in game every time.
--
-- uses hebnix.chat.send(channel, message), which taps whatever key you've
-- actually got that channel bound to, types the message, and hits enter.
-- works while playing, since sending chat isn't a competitive advantage.

local plugin = {}

local trashtalk = require("trashtalk")

-- only logs when "debug logs" is on in settings, so the console stays quiet
local function dlog(msg)
    if hebnix.get_bool("debug_logs", false) then hebnix.log(msg) end
end

local CHANNELS = { "global", "team", "party" }

local TRIGGERS = {
    "off",
    "goal for your team",
    "goal against your team",
    "you score an own goal",
    "you demo someone",
    "you get demoed",
    "you hit the crossbar",
    "a teammate hits the crossbar",
    "an opponent hits the crossbar",
    "you get an assist",
    "you make a save",
    "match ends",
}

local chats = {}          -- { {id=, channel=, text=, bind=, trigger=, count=, progress=}, ... }
local next_id = 1
local capture_index = nil -- index into chats currently capturing a bind
local held_binds = {}     -- index -> was it down last tick (edge detection)

-- local player identity, resolved once per match. Players[] carries a
-- PrimaryId ("Epic|<id>|0" etc), matched against Launch.log's own
-- session.primary_id - this is stable regardless of what display name RL
-- shows in-game, unlike matching by Name (which breaks if your Epic
-- account's username differs from what RL actually displays, common on
-- non-Windows Epic launchers). Name-matching only kicks in as a fallback
-- if primary_id isn't available on either side.
local log_key = nil
local local_username = nil
local local_primary_id = nil
local my_shortcut = nil
local my_team_num = nil

-- per-team score snapshot from the last UpdateState, used to work out which
-- team a goal actually benefited (own goals still count for the other team).
local team_scores = {}
local pending_goal = nil -- {scorer_shortcut=, scorer_team=, pre_scores=, ts=}

-- live chat log shown on the right of the settings page. fed by Hebnix's
-- "ChatMessage" event (Settings > Hebnix > System > Export LAN Chat), and
-- cleared whenever a new match starts. lines: {sender=, text=, time=}
local CHAT_LOG_MAX = 200
local chat_log = {}
local chat_names = {}     -- account id (lowercase) -> display name, from UpdateState
local chat_match_guid = nil
local chat_teams = {}     -- account id (lowercase) -> TeamNum, from UpdateState

-- AI trash talker (trashtalk.lua does the prompt, request and filtering).
-- one request in flight at most; replies are only typed into game chat on
-- dead-ball moments (goal replay, match end) so the typing can't wreck
-- your own controls mid-play.
local AI_TIMEOUT = 10         -- seconds; a late roast is a stale roast
local AI_TEST_TIMEOUT = 90    -- the test button also warms the model up
local AI_QUEUE_TTL = 20
local AI_MATCH_GRACE = 10     -- no roasts in the first seconds of a match
local AI_TRIGGERS = {
    -- kind -> settings key, label
    { kind = "chat", key = "ai_on_chat", label = "an opponent types in chat" },
    { kind = "goal", key = "ai_on_goal", label = "your team scores" },
    { kind = "own_goal", key = "ai_on_own_goal", label = "an opponent scores an own goal" },
    { kind = "demo", key = "ai_on_demo", label = "you demo an opponent" },
    { kind = "crossbar", key = "ai_on_crossbar", label = "an opponent hits the crossbar" },
    { kind = "win", key = "ai_on_win", label = "your team wins" },
}
local ai_busy = nil           -- {id=, ts=, kind=, test=}
local ai_seq = 0
local ai_last = -1e9          -- monotonic time of the last request
local ai_count = 0            -- lines sent this match
local ai_match_start = nil
local ai_queue = nil          -- {line=, ts=}
local ai_recent = {}          -- lines we sent, so they're never answered
local safe_to_type = true     -- false while the ball is in play
local ai_new_match            -- defined with the rest of the AI code below

-- persistence

local function save_chats()
    hebnix.set("chats", hebnix.json_encode(chats))
end

local function load_chats()
    local raw = hebnix.get_string("chats", "[]")
    local ok, decoded = pcall(hebnix.json_decode, raw)
    chats = (ok and type(decoded) == "table") and decoded or {}

    -- backfill ids for entries saved before "id" existed
    local needs_save = false
    for _, chat in ipairs(chats) do
        if chat.id == nil then
            chat.id = next_id
            next_id = next_id + 1
            needs_save = true
        elseif chat.id >= next_id then
            next_id = chat.id + 1
        end
    end
    if needs_save then
        save_chats()
    end
end

-- chat log

-- the account-id portion only ("Epic|abc123|0" -> "abc123"); same job as
-- account_id() below, which is defined after this section
local function account_id_of(primary_id)
    if not primary_id or primary_id == "" then
        return nil
    end
    return string.lower(tostring(primary_id)):match("^[^|]+|([^|]+)")
end

local function clear_chat_log()
    chat_log = {}
end

local function add_chat_line(sender, text, time, tag)
    chat_log[#chat_log + 1] = { sender = sender, text = text, time = time, tag = tag }
    if #chat_log > CHAT_LOG_MAX then
        table.remove(chat_log, 1)
    end
end

-- trash talker status lines in the chat log ("[AI]", "[AI blocked]", ...)
local function ai_note(tag, text)
    add_chat_line("", text, os.time(), tag)
end

-- remembers who is who for the log, and clears the log when the match changes
-- (MatchGuid differs from the last UpdateState)
local function track_match(update_state)
    local guid = update_state.MatchGuid
    if guid ~= nil and guid ~= "" and guid ~= chat_match_guid then
        if chat_match_guid ~= nil then
            clear_chat_log()
            ai_new_match()
        end
        chat_match_guid = guid
    end
    for _, p in ipairs(update_state.Players or {}) do
        local id = account_id_of(p.PrimaryId or p.primary_id)
        if id and p.Name then
            chat_names[id] = p.Name
        end
        if id and p.TeamNum ~= nil then
            chat_teams[id] = p.TeamNum
        end
    end
end

-- firing

-- fires a chat once its trigger has happened chat.count times, then resets
-- the count so it keeps firing every Nth occurrence (count defaults to 1,
-- i.e. every time).
local function fire_chats_for(trigger)
    local changed = false
    for _, chat in ipairs(chats) do
        if chat.trigger == trigger then
            local need = math.max(1, chat.count or 1)
            chat.progress = (chat.progress or 0) + 1
            changed = true
            if chat.progress >= need then
                chat.progress = 0
                -- same unfocused-throws hazard as the bind-press path below
                pcall(hebnix.chat.send, chat.channel, chat.text)
            end
        end
    end
    if changed then
        save_chats()
    end
end

-- local player resolution

-- the account-id portion only ("Epic|abc123|0" -> "abc123"), so platform-
-- prefix casing/naming differences between RL's own PrimaryId and the one
-- built from Launch.log (e.g. "epic" vs "Epic") don't matter.
local function account_id(primary_id)
    if not primary_id or primary_id == "" then
        return nil
    end
    return string.lower(tostring(primary_id)):match("^[^|]+|([^|]+)")
end

local function resolve_local_player(update_state)
    if my_shortcut ~= nil or (local_username == nil and local_primary_id == nil) then
        return
    end
    local local_account_id = account_id(local_primary_id)
    for _, p in ipairs(update_state.Players or {}) do
        local p_account_id = account_id(p.PrimaryId or p.primary_id)
        local matched
        if local_account_id and p_account_id then
            matched = p_account_id == local_account_id
        else
            matched = local_username ~= nil and p.Name == local_username
        end
        if matched then
            my_shortcut = p.Shortcut
            my_team_num = p.TeamNum
            break
        end
    end
end

-- AI trash talker

local function ai_config()
    return {
        provider = hebnix.get_string("ai_provider", "ollama"),
        ollama_url = hebnix.get_string("ai_ollama_url", ""),
        ollama_model = hebnix.get_string("ai_ollama_model", ""),
        gemini_key = hebnix.get_string("ai_gemini_key", ""),
        gemini_model = hebnix.get_string("ai_gemini_model", ""),
    }
end

local function ai_extra_blocked()
    local words = {}
    for word in hebnix.get_string("ai_extra_block", ""):gmatch("[^,%s]+") do
        words[#words + 1] = word
    end
    return words
end

local function is_my_account(id)
    return local_primary_id ~= nil and id ~= nil and id == account_id(local_primary_id)
end

-- the last few real chat lines, for context
local function ai_recent_chat()
    local lines = {}
    for i = #chat_log, 1, -1 do
        local line = chat_log[i]
        if not line.tag then
            local id = string.lower(tostring(line.sender or ""))
            local who = is_my_account(id) and "me" or (chat_names[id] or "someone")
            table.insert(lines, 1, who .. ": " .. tostring(line.text))
            if #lines >= 4 then break end
        end
    end
    return lines
end

local function ai_send(line)
    local channel = hebnix.get_string("ai_channel", "global")
    local ok, err = pcall(hebnix.chat.send, channel, line)
    if ok then
        ai_count = ai_count + 1
        ai_recent[#ai_recent + 1] = line
        if #ai_recent > 20 then table.remove(ai_recent, 1) end
        ai_note("[AI]", line)
    else
        ai_note("[AI not sent]", line .. "  (" .. tostring(err):gsub("^.-: ", "") .. ")")
    end
end

local function ai_deliver(line, test)
    if test or hebnix.get_bool("ai_preview", true) then
        ai_note("[AI preview]", line)
    elseif safe_to_type then
        ai_send(line)
    else
        ai_queue = { line = line, ts = hebnix.monotonic_seconds() }
    end
end

-- kind is one of the AI_TRIGGERS kinds, context a plain description of
-- what just happened. test skips the enabled/cooldown/limit checks.
local function ai_trigger(kind, context, test)
    local now = hebnix.monotonic_seconds()
    if not test then
        if not hebnix.get_bool("ai_enabled", false) then return end
        for _, t in ipairs(AI_TRIGGERS) do
            if t.kind == kind and not hebnix.get_bool(t.key, true) then return end
        end
        if ai_count >= math.floor(hebnix.get_number("ai_max_per_match", 6)) then return end
        if now - ai_last < hebnix.get_number("ai_cooldown", 25) then return end
        if ai_match_start and now - ai_match_start < AI_MATCH_GRACE then return end
        if ai_queue then return end
    end
    if ai_busy then return end

    local cfg = ai_config()
    if cfg.provider == "gemini" and cfg.gemini_key == "" then
        ai_note("[AI error]", "no Gemini API key set")
        return
    end

    local prompt = { "Event: " .. context }
    local recent = ai_recent_chat()
    if #recent > 0 then
        prompt[#prompt + 1] = "Recent chat (do not repeat it):\n" .. table.concat(recent, "\n")
    end
    prompt[#prompt + 1] = "Your line:"
    local url, body, headers = trashtalk.build_request(
        cfg,
        trashtalk.system_prompt(hebnix.get_number("ai_spice", 2)),
        table.concat(prompt, "\n\n")
    )
    ai_seq = ai_seq + 1
    ai_busy = { id = "ai_" .. ai_seq, ts = now, kind = kind, test = test, provider = cfg.provider }
    ai_last = now
    dlog("AI request (" .. kind .. "): " .. context)
    hebnix.http_request_async(ai_busy.id, "POST", url, body, headers)
end

local function ai_handle_result(req_id, status, body)
    local req = ai_busy
    if not req or req.id ~= req_id then
        return
    end
    ai_busy = nil
    local raw, err = trashtalk.parse_response(req.provider, status, body)
    if not raw then
        ai_note("[AI error]", err)
        return
    end
    local line, why = trashtalk.vet(raw, ai_extra_blocked())
    if not line then
        local shown = tostring(raw):gsub("[\r\n]+", " ")
        ai_note("[AI blocked]", why .. "  (" .. shown:sub(1, 80) .. ")")
        if not hebnix.get_bool("ai_fallback", true) then
            return
        end
        line = trashtalk.canned(req.kind)
    end
    ai_deliver(line, req.test)
end

local function ai_tick()
    local now = hebnix.monotonic_seconds()
    if ai_busy and now - ai_busy.ts > (ai_busy.test and AI_TEST_TIMEOUT or AI_TIMEOUT) then
        ai_note("[AI error]", "no reply in time, dropped")
        ai_busy = nil
    end
    if ai_queue then
        if now - ai_queue.ts > AI_QUEUE_TTL then
            ai_note("[AI dropped]", ai_queue.line .. "  (no safe moment to type it)")
            ai_queue = nil
        elseif safe_to_type then
            local line = ai_queue.line
            ai_queue = nil
            ai_send(line)
        end
    end
end

local function ai_on_chat(d)
    local id = string.lower(tostring(d.sender or ""))
    if id == "" or is_my_account(id) then
        return
    end
    for _, line in ipairs(ai_recent) do
        if line == d.text then return end
    end
    local team = chat_teams[id]
    if team ~= nil and my_team_num ~= nil and team == my_team_num then
        return -- teammate
    end
    local name = chat_names[id] or "an opponent"
    ai_trigger("chat", "Opponent \"" .. name .. "\" typed in chat: \"" .. tostring(d.text) .. "\"")
end

local function score_text(scores)
    local mine = scores[my_team_num] or 0
    local theirs = 0
    for team_num, score in pairs(scores) do
        if team_num ~= my_team_num then theirs = score end
    end
    return " Score is now " .. mine .. "-" .. theirs .. " to us."
end

-- per-match limits reset; called on MatchCreated and when the MatchGuid
-- changes (joining mid-match doesn't always send MatchCreated)
function ai_new_match()
    ai_count = 0
    ai_match_start = hebnix.monotonic_seconds()
    ai_queue = nil
    safe_to_type = true
end

-- goal handling: GoalScored fires immediately, but doesn't say which team's
-- score it actually counted for (an own goal counts for the other team) so
-- the resolution waits for the next UpdateState and diffs team scores.

local function resolve_pending_goal(benefiting_team, scores)
    local goal = pending_goal
    pending_goal = nil
    if goal == nil then
        return
    end
    if my_team_num ~= nil then
        if benefiting_team == my_team_num then
            fire_chats_for("goal for your team")
        else
            fire_chats_for("goal against your team")
        end
    end
    if my_shortcut ~= nil and goal.scorer_shortcut == my_shortcut and goal.scorer_team ~= benefiting_team then
        fire_chats_for("you score an own goal")
    end
    if my_team_num ~= nil and benefiting_team == my_team_num then
        local scorer = goal.scorer_name or "someone"
        if goal.scorer_team ~= nil and goal.scorer_team ~= benefiting_team then
            ai_trigger("own_goal", "Opponent " .. scorer .. " just scored an own goal for us." .. score_text(scores))
        else
            local who = goal.scorer_shortcut == my_shortcut and "I" or ("My teammate " .. scorer)
            ai_trigger("goal", who .. " just scored against the opponents." .. score_text(scores))
        end
    end
end

local function update_team_scores(update_state)
    local game = update_state.Game or {}
    local new_scores = {}
    for _, t in ipairs(game.Teams or {}) do
        new_scores[t.TeamNum] = t.Score
    end

    if pending_goal then
        for team_num, score in pairs(new_scores) do
            local prev = pending_goal.pre_scores[team_num] or 0
            if score > prev then
                resolve_pending_goal(team_num, new_scores)
                break
            end
        end
        -- drop it if we somehow never see the score change land
        if pending_goal and hebnix.monotonic_seconds() - pending_goal.ts > 5 then
            pending_goal = nil
        end
    end

    team_scores = new_scores
end

local function handle_goal_scored(d)
    local scorer = d.Scorer or {}
    pending_goal = {
        scorer_shortcut = scorer.Shortcut,
        scorer_team = scorer.TeamNum,
        scorer_name = scorer.Name,
        pre_scores = team_scores,
        ts = hebnix.monotonic_seconds(),
    }
end

local function handle_crossbar_hit(d)
    local hitter = d.BallLastTouch and d.BallLastTouch.Player
    if not hitter or my_shortcut == nil then
        return
    end
    if hitter.Shortcut == my_shortcut then
        fire_chats_for("you hit the crossbar")
    elseif hitter.TeamNum == my_team_num then
        fire_chats_for("a teammate hits the crossbar")
    else
        fire_chats_for("an opponent hits the crossbar")
        ai_trigger("crossbar", "Opponent " .. tostring(hitter.Name or "someone") .. " hit the crossbar and did not score.")
    end
end

local function handle_statfeed(d)
    if my_shortcut == nil then
        return
    end
    local main_shortcut = d.MainTarget and d.MainTarget.Shortcut
    local secondary_shortcut = d.SecondaryTarget and d.SecondaryTarget.Shortcut

    if d.EventName == "Demolish" then
        if main_shortcut == my_shortcut then
            fire_chats_for("you demo someone")
            local victim = d.SecondaryTarget
            if victim and (my_team_num == nil or victim.TeamNum ~= my_team_num) then
                ai_trigger("demo", "I just demolished opponent " .. tostring(victim.Name or "someone") .. ".")
            end
        elseif secondary_shortcut == my_shortcut then
            fire_chats_for("you get demoed")
        end
    elseif d.EventName == "Assist" and main_shortcut == my_shortcut then
        fire_chats_for("you get an assist")
    elseif d.EventName == "Save" and main_shortcut == my_shortcut then
        fire_chats_for("you make a save")
    end
end

-- lifecycle

function plugin.on_load()
    load_chats()
    log_key = hebnix.parse_launch_log_async(false)
    hebnix.log("QuickChat loaded, " .. #chats .. " saved message(s)")
end

function plugin.on_game_event(event_type, event)
    local d = event.data or {}

    if event_type == "ChatMessage" then
        add_chat_line(d.sender, d.text, d.time)
        ai_on_chat(d)
    elseif event_type == "MatchCreated" then
        clear_chat_log()
        ai_new_match()
    elseif event_type == "GoalReplayStart" then
        safe_to_type = true
    elseif event_type == "CountdownBegin" or event_type == "RoundStarted" then
        safe_to_type = false
    elseif event_type == "UpdateState" then
        track_match(d)
        resolve_local_player(d)
        update_team_scores(d)
    elseif event_type == "GoalScored" then
        safe_to_type = true
        handle_goal_scored(d)
    elseif event_type == "CrossbarHit" then
        handle_crossbar_hit(d)
    elseif event_type == "StatfeedEvent" then
        -- swap this log line out once you've confirmed the real EventName
        -- strings your account's matches send for assists/saves.
        dlog("Statfeed: " .. tostring(d.EventName) .. " (main=" .. tostring((d.MainTarget or {}).Name) .. ")")
        handle_statfeed(d)
    elseif event_type == "MatchEnded" then
        safe_to_type = true
        fire_chats_for("match ends")
        if my_team_num ~= nil and d.WinnerTeamNum == my_team_num then
            ai_trigger("win", "We just won the match." .. score_text(team_scores))
        end
    elseif event_type == "GameLeft" or event_type == "MatchDestroyed" then
        my_shortcut = nil
        my_team_num = nil
        team_scores = {}
        pending_goal = nil
        ai_queue = nil
        safe_to_type = true
        for _, chat in ipairs(chats) do
            chat.progress = 0
        end
        save_chats()
    end
end

function plugin.on_http_result(req_id, status, body, headers)
    ai_handle_result(req_id, status, body)
end

function plugin.on_tick()
    ai_tick()

    -- resolve local player's identity once, from Launch.log
    if local_username == nil and log_key then
        local res = hebnix.launch_log_result(log_key)
        if res ~= nil and res ~= "pending" then
            local session = res.session or {}
            local_username = session.username
            local_primary_id = session.primary_id
            log_key = nil
        end
    end

    -- poll an in-flight bind capture
    if capture_index ~= nil then
        local status, bind = hebnix.capture_bind_result()
        if status == "done" then
            chats[capture_index].bind = bind
            save_chats()
            -- the key just used to capture this bind is often still
            -- physically held down for a tick or two after capture
            -- completes; mark it as already-held so the fire-on-press loop
            -- below doesn't treat that as a fresh press and try to send
            -- immediately (usually while focus is still on Hebnix's own
            -- settings window, not Rocket League, which hebnix.chat.send
            -- rejects outright and crashes the whole plugin on).
            held_binds[capture_index] = true
            capture_index = nil
        elseif status == "timeout" then
            capture_index = nil
        end
        return
    end

    -- fire any chat whose bind is freshly pressed. only while connected to
    -- RL, so this can't fire into some other focused app.
    if not hebnix.rl_connected() then
        held_binds = {}
        return
    end
    for i, chat in ipairs(chats) do
        local bind = chat.bind
        if bind and bind ~= "" then
            local down = hebnix.is_bind_pressed(bind)
            if down and not held_binds[i] then
                -- hebnix.chat.send throws (not just returns false) if RL isn't
                -- focused when this fires - e.g. the bind key is still held
                -- while alt-tabbed back to Hebnix's own Settings window, or
                -- shared with some other app's shortcut. rl_connected() only
                -- means the game process is running, not that it has focus,
                -- so this can happen on any freshly-pressed bind, not just
                -- right after capture. an uncaught error here force-disables
                -- the whole plugin, so pcall it instead of letting it crash.
                pcall(hebnix.chat.send, chat.channel, chat.text)
            end
            held_binds[i] = down
        end
    end
end

local function chat_line_label(line)
    local clock = ""
    if line.time then
        local ok, text = pcall(os.date, "%H:%M:%S", line.time)
        if ok then clock = "[" .. text .. "] " end
    end
    if line.tag then
        return clock .. line.tag .. " " .. tostring(line.text), false, true
    end
    local id = string.lower(tostring(line.sender or ""))
    local mine = local_primary_id ~= nil and id ~= "" and id == account_id_of(local_primary_id)
    local who = chat_names[id] or (mine and local_username) or string.sub(id, 1, 8)
    return clock .. who .. ": " .. tostring(line.text), mine
end

local function draw_chat_log(ui)
    ui.heading("Chat log")
    ui.label("Clears when a new match starts.")
    if ui.button("Clear") then
        clear_chat_log()
    end
    ui.space(4)
    if #chat_log == 0 then
        ui.label("No chat yet. Needs Settings > Hebnix > System > Export LAN Chat.")
        return
    end
    ui.scroll_area(420, function(ui)
        for _, line in ipairs(chat_log) do
            local text, mine, ai = chat_line_label(line)
            if ai then
                ui.colored_label("#e67e22", text)
            elseif mine then
                ui.colored_label("#5dade2", text)
            else
                ui.label(text)
            end
        end
    end)
end

local function draw_trash_talker(ui)
    ui.label("Reads the LAN chat log and match events, and roasts the other team's")
    ui.label("gameplay in game chat. Needs Export LAN Chat on for chat replies.")
    ui.space(4)
    ui.checkbox("ai_enabled", "Enabled", false)
    ui.checkbox("ai_preview", "Preview only (show lines here, never type them in game)", true)
    ui.space(4)

    local provider = ui.combo_box("ai_provider", "Provider", { "ollama", "gemini" })
    if provider == "gemini" then
        if hebnix.get_bool("ai_show_key", false) then
            ui.text_input("ai_gemini_key", "Gemini API key (press Enter to save)")
        else
            local has_key = hebnix.get_string("ai_gemini_key", "") ~= ""
            ui.label(has_key and "API key saved (hidden)" or "No API key yet")
        end
        ui.checkbox("ai_show_key", "Show / edit API key", false)
        ui.text_input("ai_gemini_model", "model, default gemini-2.5-flash")
        ui.label("The key is stored unencrypted in Hebnix's plugin settings.")
    else
        ui.text_input("ai_ollama_url", "Ollama URL, default http://localhost:11434")
        ui.text_input("ai_ollama_model", "model, default gemma3:4b")
    end
    ui.space(4)

    ui.combo_box("ai_channel", "Channel", { "global", "team" })
    ui.slider("ai_spice", "Spice (1 friendly, 3 cocky)", 1, 3, 2)
    ui.slider("ai_cooldown", "Cooldown (seconds)", 10, 120, 25)
    ui.slider("ai_max_per_match", "Max lines per match", 1, 20, 6)
    ui.space(4)
    ui.label("Roast when:")
    for _, t in ipairs(AI_TRIGGERS) do
        ui.checkbox(t.key, t.label, true)
    end
    ui.space(4)
    ui.checkbox("ai_fallback", "Use a canned line when the AI's line gets blocked", true)
    ui.text_input("ai_extra_block", "extra blocked words, comma separated")
    ui.label("Lines with slurs, protected traits (race, gender, religion...), family,")
    ui.label("sex, self-harm or swearing are always blocked before sending.")
    ui.space(4)
    ui.horizontal(function()
        if ai_busy then
            ui.colored_label("#d35400", "thinking...")
        elseif ui.button("Test") then
            ai_trigger("goal", "I just scored against the opponents from midfield. Score is now 2-1 to us.", true)
        end
        ui.label("Lines this match: " .. ai_count .. (ai_queue and "  (one waiting for a dead ball)" or ""))
    end)
end

local function draw_settings(ui)
    ui.checkbox("debug_logs", "debug logs (spams the console, off by default)", false)
    ui.space(6)
    ui.heading("Quick Chat")
    ui.label("Save a message, give it a hotkey and/or an in-game trigger.")
    ui.space(6)

    if #chats == 0 then
        ui.label("No saved messages yet.")
    end
    for i, chat in ipairs(chats) do
        ui.horizontal(function()
            ui.label("[" .. chat.channel .. "]")
            ui.label(chat.text)
            ui.label("bind: " .. (chat.bind and chat.bind ~= "" and chat.bind or "none"))
            if capture_index == i then
                ui.colored_label("#d35400", "press a key...")
            elseif ui.button("Set bind") then
                capture_index = i
                hebnix.capture_bind_async(10)
            end
            if ui.button("Remove") then
                table.remove(chats, i)
                save_chats()
            end
        end)
        ui.horizontal(function()
            local trigger_key = "trigger_" .. chat.id
            local wanted = chat.trigger or "off"
            if hebnix.get_string(trigger_key, "") ~= wanted then
                hebnix.set(trigger_key, wanted)
            end
            local trigger = ui.combo_box(trigger_key, "On event", TRIGGERS)
            if trigger ~= wanted then
                chat.trigger = trigger
                save_chats()
            end

            if trigger ~= "off" then
                local count_key = "count_" .. chat.id
                local wanted_count = chat.count or 1
                if hebnix.get_number(count_key, 0) ~= wanted_count then
                    hebnix.set(count_key, wanted_count)
                end
                local count = math.floor(ui.slider(count_key, "fire after", 1, 20, wanted_count) + 0.5)
                if count ~= wanted_count then
                    chat.count = count
                    save_chats()
                end
                ui.label("occurrence(s)  (" .. (chat.progress or 0) .. "/" .. count .. " so far)")
            end
        end)
        ui.space(4)
    end
    ui.space(6)

    ui.heading("Add message")
    local channel = ui.combo_box("new_channel", "Channel", CHANNELS)
    local text = ui.text_input("new_text", "type your message")
    if ui.button("Add") and text ~= "" then
        table.insert(chats, {
            id = next_id, channel = channel, text = text, bind = "",
            trigger = "off", count = 1, progress = 0,
        })
        next_id = next_id + 1
        save_chats()
        hebnix.set("new_text", "")
    end

    ui.space(6)
    ui.collapsing("AI trash talker", function(ui) draw_trash_talker(ui) end)

    ui.space(6)
    ui.label("Local player: " .. tostring(local_username or "resolving...")
        .. (my_shortcut and (", team " .. tostring(my_team_num)) or ""))
end

function plugin.on_settings(ui)
    ui.columns(function(ui) draw_settings(ui) end, function(ui) draw_chat_log(ui) end, 300)
end

return plugin
