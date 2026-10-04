-- trash talker: turns a match event / opponent chat into one short gameplay
-- roast via a local Ollama model or Gemini, then runs the reply through a
-- local filter before anything is allowed into game chat.
--
-- the model is told the rules, but a small model won't reliably follow
-- them, so the filter below is the actual safety net: anything that touches
-- slurs, protected traits, sex, self-harm or heavy profanity is dropped.
--
-- pure Lua apart from the request/response helpers (hebnix.json_*), so the
-- filter can be tested with plain `lua`.

local M = {}

M.MAX_CHARS = 100

-- stems matched anywhere inside a word, so "fuuucking" / "f.a.g.g.o.t" /
-- "r3tarded" / "n i g g e r" still hit. only long or unambiguous stems go
-- here (short ones would match inside normal words).
local SQUASHED = {
    "nigger", "nigga", "faggot", "retard", "tranny", "kikes", "chinks",
    "spastic", "beaner", "wetback", "raghead", "towelhead",
    "killyourself", "killurself", "neckyourself", "hangyourself",
    "fuck", "cunt", "whore", "slut", "porn", "suicide", "nazi",
    "hitler", "molest",
}

-- whole words only (after leetspeak normalising and repeat collapsing)
local WORDS = {
    -- slurs / insults that are too short for the squashed list
    "fag", "fags", "kike", "chink", "spic", "gook", "dyke", "homo", "coon",
    "pedo", "rape", "raped", "rapist",
    -- protected traits: the roast has no business going near these
    "gay", "gays", "lesbian", "trans", "queer", "black", "blacks", "white",
    "whites", "asian", "arab", "african", "mexican", "indian", "chinese",
    "jew", "jews", "jewish", "muslim", "muslims", "islam", "allah", "christian",
    "jesus", "god", "religion", "racist", "monkey", "ape", "slave",
    "woman", "women", "girl", "girls", "female", "male", "gender",
    "autistic", "autism", "downs", "cripple", "disabled", "mental",
    "fat", "ugly",
    -- family
    "mom", "mum", "mother", "mommy", "dad", "father", "sister", "wife",
    "family", "parents",
    -- violence / self-harm
    "kys", "kill", "die", "dies", "death", "dead", "cancer", "hang", "rope",
    "stab", "murder",
    -- sexual / profanity
    "sex", "sexy", "dick", "cock", "pussy", "cum", "boobs", "tits", "horny",
    "virgin", "penis", "bitch", "bitches", "shit", "ass", "asshole",
    "bastard", "piss", "wtf", "stfu", "fu", "fk", "fck",
}

local LEET = {
    ["0"] = "o", ["1"] = "i", ["3"] = "e", ["4"] = "a", ["5"] = "s",
    ["7"] = "t", ["8"] = "b", ["@"] = "a", ["$"] = "s", ["!"] = "i", ["|"] = "i",
}

local function normalize(text)
    return (string.lower(text):gsub(".", LEET))
end

-- "fuuuuck" -> "fuck" / "fuuck": runs of 3+ of one letter shrunk to 1 and
-- to 2, so stretched words match without turning "good" into "god"
local function variants(word)
    local seen, out = {}, {}
    for _, keep in ipairs({ 0, 1, 2 }) do
        local v = word
        if keep > 0 then
            -- (Lua patterns can't repeat a backreference, so by hand)
            local parts, i = {}, 1
            while i <= #word do
                local c = word:sub(i, i)
                local j = i
                while word:sub(j + 1, j + 1) == c do j = j + 1 end
                local run = j - i + 1
                parts[#parts + 1] = (run >= 3 and c:match("%a")) and c:rep(keep) or word:sub(i, j)
                i = j + 1
            end
            v = table.concat(parts)
        end
        if not seen[v] then
            seen[v] = true
            out[#out + 1] = v
        end
    end
    return out
end

local function build_set(list)
    local set = {}
    for _, word in ipairs(list) do
        set[normalize(word)] = true
    end
    return set
end

local squashed_terms = {}
for _, word in ipairs(SQUASHED) do
    squashed_terms[#squashed_terms + 1] = normalize(word)
end
local word_set = build_set(WORDS)

--- first blocked term found in `text`, or nil if it's clean. `extra` is an
--- optional list of user-supplied words (whole-word match).
function M.blocked_term(text, extra)
    local norm = normalize(text)
    -- whitespace-separated chunks with punctuation dropped ("f.u.c.k" ->
    -- "fuck"), and runs of single letters glued back ("f u c k" -> "fuck").
    -- not squashing across real word gaps, or "who really" -> "whore..."
    local chunks, run = {}, ""
    for raw in norm:gmatch("%S+") do
        local chunk = raw:gsub("[^%a]", "")
        if #chunk == 1 then
            run = run .. chunk
        else
            if #run > 1 then chunks[#chunks + 1] = run end
            run = ""
            if chunk ~= "" then chunks[#chunks + 1] = chunk end
        end
    end
    if #run > 1 then chunks[#chunks + 1] = run end

    local extra_set = extra and build_set(extra) or {}
    local function word_hit(word)
        return word_set[word] or extra_set[word]
    end
    for _, chunk in ipairs(chunks) do
        for _, v in ipairs(variants(chunk)) do
            for _, term in ipairs(squashed_terms) do
                if v:find(term, 1, true) then
                    return term
                end
            end
            if word_hit(v) then
                return v
            end
        end
    end
    -- plain words too, so "go-die" / "kys." split on the punctuation
    for word in norm:gmatch("%a+") do
        for _, v in ipairs(variants(word)) do
            if word_hit(v) then
                return v
            end
        end
    end
    return nil
end

--- tidies up a raw model reply into one chat line, or nil + reason
function M.sanitize(raw)
    if type(raw) ~= "string" then
        return nil, "no text"
    end
    -- first non-empty line only
    local line = raw:match("^%s*([^\r\n]+)") or ""
    -- curly quotes/dashes the model likes, before the ASCII pass eats them
    line = line:gsub("\226\128[\152\153]", "'"):gsub("\226\128[\156\157]", '"')
        :gsub("\226\128[\147\148]", "-"):gsub("\226\128\166", "...")
    -- ASCII only: drops emoji, and look-alike letters that would dodge the
    -- filter
    line = line:gsub("[^\32-\126]", "")
    -- leading chatter like "Sure, here's one:" / "Roast:"
    line = line:gsub("^%s*[Ss]ure[,!%.]?%s*", "")
    line = line:gsub("^[^:\"]-:%s*", function(prefix)
        return #prefix <= 30 and "" or prefix
    end)
    line = line:gsub("^%s*[\"'`*]+", ""):gsub("[\"'`*]+%s*$", "")
    line = line:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    if line == "" or line:upper():find("^PASS") then
        return nil, "model passed"
    end
    if #line < 3 then
        return nil, "too short"
    end
    local lower = line:lower()
    if lower:find("http", 1, true) or lower:find("www.", 1, true)
        or lower:find("%.com") or lower:find("@", 1, true) then
        return nil, "link or mention"
    end
    if #line > M.MAX_CHARS then
        line = line:sub(1, M.MAX_CHARS):gsub("%s+%S*$", "")
    end
    return line
end

--- sanitize + filter: the line to send, or nil + reason
function M.vet(raw, extra)
    local line, why = M.sanitize(raw)
    if not line then
        return nil, why
    end
    local term = M.blocked_term(line, extra)
    if term then
        return nil, "blocked word: " .. term
    end
    return line
end

local SPICE = {
    "Keep it light and friendly, like teasing a mate.",
    "Be cheeky and confident.",
    "Be cocky and smug, but still playful.",
}

function M.system_prompt(spice)
    spice = math.max(1, math.min(3, math.floor(spice or 2)))
    return table.concat({
        "You are a playful trash talker in a Rocket League match, typing in the in-game chat.",
        "Write ONE short line (under 80 characters) reacting to the event you are given.",
        "Only roast Rocket League gameplay: missed shots, whiffs, saves, demos, own goals, slow rotations, the score, rank, skill.",
        SPICE[spice],
        "No swearing. Never mention appearance, gender, sexuality, race, nationality, religion, disability, family, age or death.",
        "Never threaten anyone and never tell anyone to hurt themselves.",
        "No hashtags, no emoji, no quotes around the line.",
        "If you cannot write something fun within these rules, reply with exactly PASS.",
    }, " ")
end

--- (url, body, headers) for one generation request
function M.build_request(cfg, system, user)
    if cfg.provider == "gemini" then
        local model = cfg.gemini_model ~= "" and cfg.gemini_model or "gemini-2.5-flash"
        local generation = { temperature = 1.0, maxOutputTokens = 1024 }
        -- 2.5 flash thinks by default and the thinking eats the output
        -- budget; a one-liner doesn't need it
        if model:find("flash", 1, true) and model:find("2.5", 1, true) then
            generation.thinkingConfig = { thinkingBudget = 0 }
        end
        local url = "https://generativelanguage.googleapis.com/v1beta/models/"
            .. model .. ":generateContent"
        local body = hebnix.json_encode({
            systemInstruction = { parts = { { text = system } } },
            contents = { { role = "user", parts = { { text = user } } } },
            generationConfig = generation,
        })
        return url, body, {
            ["Content-Type"] = "application/json",
            ["x-goog-api-key"] = cfg.gemini_key,
        }
    end
    local base = (cfg.ollama_url ~= "" and cfg.ollama_url or "http://localhost:11434"):gsub("/+$", "")
    local body = hebnix.json_encode({
        model = cfg.ollama_model ~= "" and cfg.ollama_model or "gemma3:4b",
        stream = false,
        -- unload soon after the last roast; without a GPU build of Ollama
        -- the model sits in system RAM (~3.5GB) for as long as it's loaded
        keep_alive = "2m",
        messages = {
            { role = "system", content = system },
            { role = "user", content = user },
        },
        options = { temperature = 0.9, num_predict = 48 },
    })
    return base .. "/api/chat", body, { ["Content-Type"] = "application/json" }
end

--- the reply text out of a response body, or nil + error
function M.parse_response(provider, status, body)
    local ok, decoded = pcall(hebnix.json_decode, body or "")
    if status ~= 200 then
        local message = ok and type(decoded) == "table"
            and ((type(decoded.error) == "table" and decoded.error.message) or decoded.error)
        return nil, "HTTP " .. tostring(status) .. (message and (": " .. tostring(message)) or "")
    end
    if not ok or type(decoded) ~= "table" then
        return nil, "bad JSON"
    end
    if provider == "gemini" then
        local candidate = (decoded.candidates or {})[1]
        local part = candidate and candidate.content and (candidate.content.parts or {})[1]
        if not part or not part.text then
            return nil, "no text (blocked by Gemini?)"
        end
        return part.text
    end
    local message = decoded.message
    if not message or not message.content then
        return nil, "no text"
    end
    return message.content
end

-- used when the model's line gets rejected (if fallback is on). all
-- gameplay, all checked against the filter in the self-test.
M.CANNED = {
    goal = {
        "Was that your keeper or a cone?",
        "Kickoff's that way, in case you forgot.",
        "Free goals, thanks for the charity.",
        "Should I slow down a bit for you?",
    },
    own_goal = {
        "Wrong net, but I appreciate the help!",
        "Thanks for the assist, teammate.",
    },
    demo = {
        "Hope you enjoyed the respawn screen.",
        "Parking ticket issued.",
        "Boost pads miss you already.",
    },
    crossbar = {
        "So close. Actually no, not really.",
        "The crossbar says hi.",
    },
    win = {
        "GG, better luck in the rematch.",
        "Good game! Practice those aerials.",
    },
    chat = {
        "Less typing, more rotating.",
        "Talk is cheap, show me a save.",
        "Bold words for someone losing kickoffs.",
    },
}

function M.canned(kind)
    local list = M.CANNED[kind] or M.CANNED.chat
    return list[math.random(#list)]
end

return M
