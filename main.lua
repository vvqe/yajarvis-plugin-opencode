-- OpenCode: голосовая связь колонки YaJarvis с OpenCode на компьютерах в локальной сети.
-- Связка с сервисом jarvis-opencode-bridge на каждом ПК (Node.js, порт 8766, токен в заголовке X-Token).
-- Голосовые команды работают без LLM; для LLM-режима есть инструмент opencode_ask.

local DEFAULT_PORT = 8766
local LEGACY_URL = "http://192.168.0.135:8766"
local POLL_MS = 700
local MAX_WAIT_MS = 300000
local VOICE_MAX = 560
local TOOL_MAX = 1800
local WAIT_TOOL_MS = 12000

local active = nil -- { id = "...", target = {...}, multiple = <bool>, timer = <id>, started = <ms>, source = "command"|"tool", failures = 0 }
local in_dialog = false -- идёт ли сейчас разговор с ассистентом (события dialog.*)
local pending_say = nil -- { text = "...", expires = <ms> } — ответ, который ждёт конца разговора
local PENDING_SAY_TTL_MS = 120000

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function norm(text)
  local ok, t = pcall(jarvis.norm, tostring(text or ""))
  if ok and type(t) == "string" then
    return trim(t:gsub("%s+", " "))
  end
  t = tostring(text or ""):gsub("[%.,%!%?;:%(%).%\"']", ""):gsub("%s+", " ")
  return trim(t)
end

-- Приводит значение поля «IP» к URL: «192.168.0.135» → «http://192.168.0.135:8766».
-- Понимает «IP», «IP:порт», «http://IP:порт», имя хоста и «*.local».
local function make_url(raw)
  local u = trim(raw)
  if u == "" then return "" end
  if u:match("^[%a][%w+.-]*://") and not u:match("^[Hh][Tt][Tt][Pp][Ss]?://") then
    return ""
  end
  if not u:match("^[Hh][Tt][Tt][Pp][Ss]?://") then u = "http://" .. u end
  local scheme, rest = u:match("^([%a][%w+.-]*)://(.*)$")
  if not scheme then return "" end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then return "" end
  rest = rest:gsub("/+$", "")
  local authority, path = rest:match("^([^/]*)(.*)$")
  if not authority or authority == "" then return "" end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^(%[.-%])%:?(%d*)$")
  else
    host, port = authority:match("^([^:]+)%:?(%d*)$")
  end
  if not host or host == "" then return "" end
  if port == "" then port = tostring(DEFAULT_PORT) end
  return scheme .. "://" .. host .. ":" .. port .. (path or "")
end

-- Список компьютеров из настроек. Старые настройки одного ПК (pc_url + token)
-- продолжают работать, пока список компьютеров ни разу не сохраняли.
local function parse_computers()
  local s = jarvis.settings or {}
  local out = {}
  local raw = s.computers
  if type(raw) == "table" then
    for _, item in ipairs(raw) do
      if type(item) == "table" then
        local ip = trim(item.ip)
        local url = make_url(ip)
        local tok = trim(item.token)
        if url ~= "" and tok ~= "" then
          local name = trim(item.name)
          if name == "" then name = ip end
          out[#out + 1] = { name = name, url = url, token = tok }
        end
      end
    end
    return out
  end
  local tok = trim(s.token)
  if tok ~= "" then
    local url = make_url(s.pc_url)
    if url == "" then url = LEGACY_URL end
    out[1] = { name = "Компьютер", url = url, token = tok }
  end
  return out
end

local function need_config()
  return "Не настроен ни один компьютер. Добавьте компьютер в настройках плагина."
end

local function list_names(list)
  local names = {}
  for _, c in ipairs(list) do names[#names + 1] = "«" .. c.name .. "»" end
  return table.concat(names, ", ")
end

-- Основа имени без последней буквы: «Кухня» → «кухн» (чтобы понимать «на кухне»).
local function name_stem(n)
  local len = utf8.len(n)
  if not len or len < 5 then return nil end
  local cut = utf8.offset(n, len)
  if not cut or cut <= 1 then return nil end
  local stem = n:sub(1, cut - 1)
  if (utf8.len(stem) or 0) < 4 then return nil end
  return stem
end

local function match_computer(t, list)
  local best, best_len = nil, -1
  for _, c in ipairs(list) do
    local n = norm(c.name)
    if n ~= "" then
      local hit = t:find(n, 1, true) ~= nil
      if not hit then
        local stem = name_stem(n)
        if stem then hit = t:find(stem, 1, true) ~= nil end
      end
      if hit then
        local l = utf8.len(n) or #n
        if l > best_len then best, best_len = c, l end
      end
    end
  end
  return best
end

local function find_by_name(list, name)
  local want = norm(name)
  if want == "" then return nil end
  for _, c in ipairs(list) do
    if norm(c.name) == want then return c end
  end
  for _, c in ipairs(list) do
    local n = norm(c.name)
    if n ~= "" and (utf8.len(n) or 0) >= 3 and (want:find(n, 1, true) or n:find(want, 1, true)) then
      return c
    end
  end
  return nil
end

local function on_phrase(target, multiple)
  if multiple and target then return " на компьютере «" .. target.name .. "»" end
  return ""
end

-- Вызов сервиса на ПК. Возвращает (data, nil) или (nil, error_text).
local function call(target, action, method, body, timeout_ms)
  if type(target) ~= "table" or trim(target.url) == "" or trim(target.token) == "" then
    return nil, "не указан адрес или токен сервиса на ПК"
  end
  local url = target.url .. "/" .. action
  local opts = {
    method = method or "GET",
    headers = {
      ["X-Token"] = target.token,
      ["Accept"] = "application/json",
    },
    timeout_ms = timeout_ms or 5000,
  }
  if body ~= nil then
    opts.headers["Content-Type"] = "application/json"
    opts.body = jarvis.json.encode(body)
  end
  local ok, resp = pcall(jarvis.fetch, url, opts)
  if not ok then
    return nil, tostring(resp)
  end
  local data = nil
  if type(resp) == "table" and resp.body and resp.body ~= "" then
    local okj, decoded = pcall(jarvis.json.decode, resp.body)
    if okj then data = decoded end
  end
  if type(resp) == "table" and resp.ok then
    return data or { ok = true }
  end
  local msg = nil
  if type(data) == "table" and data.error then msg = tostring(data.error) end
  local status_code = type(resp) == "table" and resp.status or "?"
  return nil, msg or ("HTTP " .. tostring(status_code))
end

local function ping(target)
  return call(target, "ping", "GET", nil, 4000)
end

local function ask(target, text, new_session)
  return call(target, "ask", "POST", { text = text, new_session = new_session == true }, 5000)
end

local function result(target, id)
  return call(target, "result?id=" .. jarvis.urlencode(id), "GET", nil, 5000)
end

local function wait_result(target, id, timeout_ms)
  return call(target, "wait?id=" .. jarvis.urlencode(id) .. "&timeout_ms=" .. tostring(timeout_ms), "GET", nil, timeout_ms + 3000)
end

local function cancel_remote(target)
  return call(target, "cancel", "POST", {}, 4000)
end

local function reset_remote(target)
  return call(target, "reset", "POST", {}, 4000)
end

local function last_remote(target)
  return call(target, "last", "GET", nil, 4000)
end

-- Убирает Markdown/код и обрезает текст до max_chars символов UTF-8.
local function clean_for_voice(text, max_chars)
  local t = tostring(text or "")
  t = t:gsub("\27%[[%d;]*[%a]", "")
  t = t:gsub("```[%w_+%-]*%s*(.-)```", " Код пропущен. ")
  t = t:gsub("```.*$", " Код пропущен. ")
  t = t:gsub("!%[([^%]]*)%]%([^%)]*%)", "%1")
  t = t:gsub("%[([^%]]*)%]%([^%)]*%)", "%1")
  t = t:gsub("`([^`]*)`", "%1")
  t = t:gsub("%*%*", "")
  t = t:gsub("__", "")
  t = t:gsub("`", "")
  t = t:gsub("^%s*#+%s*", "")
  t = t:gsub("\n%s*#+%s*", "\n")
  t = t:gsub("^%s*[%-%*%+]%s+", "")
  t = t:gsub("\n%s*[%-%*%+]%s+", "\n")
  t = t:gsub("\n%s*%d+[%.%)]%s+", "\n")
  t = t:gsub("\n%s*>%s*", "\n")
  t = t:gsub("|", " ")
  t = t:gsub("%s+", " ")
  t = trim(t)
  if t == "" then return "" end
  local len = utf8.len(t)
  if not len then
    if #t > max_chars then return t:sub(1, max_chars) .. "…" end
    return t
  end
  if len <= max_chars then return t end
  local cut = utf8.offset(t, max_chars + 1)
  if not cut then return t end
  local head = t:sub(1, cut - 1)
  local last_space = head:match("^.*()%s")
  if last_space and last_space > #head * 0.6 then
    head = head:sub(1, last_space - 1)
  end
  head = trim(head)
  if head == "" then head = t:sub(1, cut - 1) end
  return head .. "…"
end

-- Сказать текст голосом. Если сейчас идёт разговор с ассистентом, ядро молча
-- пропускает jarvis.say («не перебиваем разговор»), поэтому запоминаем текст
-- и скажем его, когда разговор закончится (событие dialog.ended).
local function say_when_possible(text)
  local t = trim(text)
  if t == "" then return end
  if in_dialog then
    pending_say = { text = t, expires = jarvis.now() + PENDING_SAY_TTL_MS }
    pcall(jarvis.log, "OpenCode: ответ готов, скажу после окончания разговора")
    return
  end
  pending_say = nil
  pcall(jarvis.say, t)
end

local function speak_answer(answer)
  local text = clean_for_voice(answer, VOICE_MAX)
  if text == "" then
    text = "Опенкод ответил, но в ответе только код или разметка. Лучше посмотреть на компьютере."
  end
  say_when_possible(text)
end

local function stop_polling()
  if active and active.timer then
    pcall(jarvis.timers.cancel, active.timer)
  end
  active = nil
end

local function start_polling(id, target, source)
  stop_polling()
  active = { id = id, target = target, multiple = #parse_computers() > 1, started = jarvis.now(), source = source or "command", failures = 0 }
  jarvis.status("Думает…")

  local poll_once
  local function next_poll(delay)
    if not active or active.id ~= id then return end
    local ok, tid = pcall(jarvis.timers.after, delay, function()
      if not active or active.id ~= id then return end
      poll_once(id)
    end)
    if ok then active.timer = tid else active = nil end
  end

  poll_once = function(job_id)
    if not active or active.id ~= job_id then return end
    local target_now = active.target
    local multiple_now = active.multiple
    local on = on_phrase(target_now, multiple_now)
    if jarvis.now() - active.started > MAX_WAIT_MS then
      stop_polling()
      jarvis.status("Готов")
      say_when_possible("Опенкод" .. on .. " слишком долго не отвечает. Запрос отменён.")
      return
    end
    local data = result(target_now, job_id)
    if not active or active.id ~= job_id then return end
    if not data then
      active.failures = (active.failures or 0) + 1
      if active.failures >= 5 then
        stop_polling()
        jarvis.status("Готов")
        say_when_possible("Потерял связь с сервисом Опенкода" .. on .. ".")
        return
      end
      next_poll(POLL_MS)
      return
    end
    active.failures = 0
    local st = tostring(data.status or "")
    if st == "pending" or st == "queued" then
      next_poll(POLL_MS)
      return
    end
    stop_polling()
    jarvis.status("Готов")
    if st == "done" then
      speak_answer(data.answer)
    elseif st == "error" then
      local msg = clean_for_voice(data.error or "неизвестная ошибка", 300)
      if msg == "" then msg = "неизвестная ошибка" end
      say_when_possible("Опенкод" .. on .. " не смог ответить: " .. msg)
    elseif st == "cancelled" then
      say_when_possible("Запрос к Опенкоду" .. on .. " отменён.")
    else
      say_when_possible("Опенкод" .. on .. " вернул неожиданный ответ.")
    end
  end

  next_poll(POLL_MS)
end

local function submit(text, target, opts)
  opts = opts or {}
  local prompt = trim(text)
  if prompt == "" then return nil, "пустой запрос" end
  if not target then return nil, "не указан адрес или токен сервиса на ПК" end
  stop_polling()
  pending_say = nil
  local data, err = ask(target, prompt, opts.new_session == true)
  if not data then return nil, tostring(err) end
  if not data.id then return nil, "сервис не вернул номер запроса" end
  start_polling(data.id, target, opts.source)
  return data.id, nil
end

local function status_one(target, multiple)
  local data, err = ping(target)
  local on = on_phrase(target, multiple)
  if not data then
    return "Опенкод" .. on .. " не отвечает: " .. tostring(err)
  end
  if data.busy then
    return "Опенкод" .. on .. " на связи и сейчас думает над запросом."
  end
  return "Опенкод" .. on .. " на связи."
end

local function cancel_request(target, multiple)
  local on = on_phrase(target, multiple)
  stop_polling()
  pending_say = nil
  local data, err = cancel_remote(target)
  if not data then
    return "Не удалось связаться с сервисом Опенкода" .. on .. ": " .. tostring(err)
  end
  if data.cancelled then
    return "Отменил запрос к Опенкоду" .. on .. "."
  end
  return "Сейчас нет активных запросов к Опенкоду" .. on .. "."
end

local function reset_chat(target, multiple)
  local on = on_phrase(target, multiple)
  stop_polling()
  pending_say = nil
  local data, err = reset_remote(target)
  if not data then
    return "Не удалось связаться с сервисом Опенкода" .. on .. ": " .. tostring(err)
  end
  return "Начал новый разговор с Опенкодом" .. on .. "."
end

local function last_answer(target, multiple)
  local on = on_phrase(target, multiple)
  local data, err = last_remote(target)
  if not data then
    return "Не удалось связаться с сервисом Опенкода" .. on .. ": " .. tostring(err)
  end
  local st = tostring(data.status or "")
  if st == "none" or st == "idle" or st == "" then
    return "Опенкод" .. on .. " ещё ничего не отвечал."
  end
  if st == "pending" or st == "queued" then
    return "Опенкод" .. on .. " ещё думает над запросом."
  end
  if st == "done" then
    local text = clean_for_voice(data.answer, VOICE_MAX)
    if text == "" then
      return "Последний ответ Опенкода содержит только код или разметку. Лучше посмотреть на компьютере."
    end
    return text
  end
  if st == "error" then
    local msg = clean_for_voice(data.error or "неизвестная ошибка", 300)
    if msg == "" then msg = "неизвестная ошибка" end
    return "Последний запрос к Опенкоду" .. on .. " завершился ошибкой: " .. msg
  end
  if st == "cancelled" then
    return "Последний запрос к Опенкоду" .. on .. " был отменён."
  end
  return "Опенкод" .. on .. " ещё ничего не отвечал."
end

local STATUS_PHRASES = {
  ["опенкод на связи"] = true,
  ["опен код на связи"] = true,
  ["opencode на связи"] = true,
  ["open code на связи"] = true,
  ["статус опенкода"] = true,
  ["статус опен код"] = true,
  ["статус опенкод"] = true,
  ["статус opencode"] = true,
  ["статус open code"] = true,
  ["проверь связь с опенкодом"] = true,
  ["проверь связь с опен кодом"] = true,
  ["проверь связь с opencode"] = true,
  ["проверь связь с open code"] = true,
  ["опенкод работает"] = true,
  ["опен код работает"] = true,
  ["opencode работает"] = true,
  ["open code работает"] = true,
  ["опенкод доступен"] = true,
  ["опен код доступен"] = true,
  ["связь с опенкодом"] = true,
  ["связь с опен кодом"] = true,
  ["связь с opencode"] = true,
  ["связь с open code"] = true,
}

local CANCEL_PHRASES = {
  ["отмени опенкод"] = true,
  ["отмени опен код"] = true,
  ["отмени opencode"] = true,
  ["отмени open code"] = true,
  ["останови опенкод"] = true,
  ["останови опен код"] = true,
  ["останови opencode"] = true,
  ["останови open code"] = true,
  ["прерви опенкод"] = true,
  ["прерви опен код"] = true,
  ["прерви opencode"] = true,
  ["прерви open code"] = true,
  ["хватит опенкод"] = true,
  ["хватит опен код"] = true,
  ["отмена опенкод"] = true,
  ["отмена опен код"] = true,
  ["отмени запрос опенкоду"] = true,
  ["отмени запрос опен коду"] = true,
  ["отмени запрос к опенкоду"] = true,
  ["отмени запрос к опен коду"] = true,
  ["отмени задачу опенкоду"] = true,
  ["отмени задачу опен коду"] = true,
  ["отмени запрос opencode"] = true,
  ["отмени запрос open code"] = true,
  ["отмени задачу opencode"] = true,
  ["отмени задачу open code"] = true,
}

local RESET_PHRASES = {
  ["новый чат с опенкодом"] = true,
  ["новый чат с опен кодом"] = true,
  ["начни новый чат с опенкодом"] = true,
  ["начни новый чат с опен кодом"] = true,
  ["начни новый разговор с опенкодом"] = true,
  ["начни новый разговор с опен кодом"] = true,
  ["новый разговор с опенкодом"] = true,
  ["новый разговор с опен кодом"] = true,
  ["сбрось опенкод"] = true,
  ["сбрось опен код"] = true,
  ["очисти опенкод"] = true,
  ["очисти опен код"] = true,
  ["новый чат opencode"] = true,
  ["новый чат open code"] = true,
  ["сбрось opencode"] = true,
  ["сбрось open code"] = true,
}

local LAST_PHRASES = {
  ["что ответил опенкод"] = true,
  ["что сказал опенкод"] = true,
  ["что ответил опен код"] = true,
  ["что сказал опен код"] = true,
  ["повтори ответ опенкода"] = true,
  ["повтори ответ опен кода"] = true,
  ["повтори последний ответ опенкода"] = true,
  ["повтори последний ответ опен кода"] = true,
  ["последний ответ опенкода"] = true,
  ["последний ответ опен кода"] = true,
  ["что ответил opencode"] = true,
  ["что сказал opencode"] = true,
  ["что ответил open code"] = true,
  ["что сказал open code"] = true,
}

local ASK_PREFIXES = {
  "спроси у опенкода ",
  "спроси у опен кода ",
  "спроси у опенкод ",
  "спроси у опен код ",
  "спроси опенкода ",
  "спроси опен кода ",
  "спроси опенкод ",
  "спроси опен код ",
  "передай опенкоду ",
  "передай опен коду ",
  "передай опенкод ",
  "передай опен код ",
  "передай в опенкод ",
  "передай в опен код ",
  "скажи опенкоду ",
  "скажи опен коду ",
  "скажи опенкод ",
  "скажи опен код ",
  "напиши опенкоду ",
  "напиши опен коду ",
  "напиши опенкод ",
  "напиши опен код ",
  "попроси опенкод ",
  "попроси опен код ",
  "попроси опенкода ",
  "попроси опен кода ",
  "запусти опенкод ",
  "запусти опен код ",
  "запусти в опенкоде ",
  "запусти в опен коде ",
  "у опенкода спроси ",
  "у опен кода спроси ",
  "опенкод ",
  "опен код ",
  "опенкоду ",
  "опен коду ",
  "opencode ",
  "open code ",
  "спроси opencode ",
  "спроси open code ",
  "передай opencode ",
  "передай open code ",
  "скажи opencode ",
  "скажи open code ",
  "напиши opencode ",
  "напиши open code ",
}

local EXACT_TRIGGERS = {
  ["опенкод"] = true,
  ["опен код"] = true,
  ["opencode"] = true,
  ["open code"] = true,
}

local function match_trigger(t)
  for _, p in ipairs(ASK_PREFIXES) do
    if t:sub(1, #p) == p then
      return true, trim(t:sub(#p + 1))
    end
  end
  if EXACT_TRIGGERS[t] then return true, "" end
  return false, nil
end

-- «Робот, опенкод, ...» → «опенкод, ...»: имя компьютера в начале фразы.
local function strip_leading_name(t, target)
  local n = norm(target.name)
  if n == "" then return nil end
  if t == n then return "" end
  if t:sub(1, #n + 1) == n .. " " then
    return trim(t:sub(#n + 2))
  end
  return nil
end

-- Убирает из начала вопроса «на роботе » / «у робота », если компьютер выбран по имени.
local function strip_question_target(q, target)
  local n = norm(target.name)
  if n == "" then return q end
  if q == n then return "" end
  if q:sub(1, #n + 1) == n .. " " then
    return trim(q:sub(#n + 2))
  end
  local stems = { n }
  local stem = name_stem(n)
  if stem then stems[#stems + 1] = stem end
  for _, s in ipairs(stems) do
    for _, prep in ipairs({ "на ", "у ", "для ", "с " }) do
      local prefix = prep .. s
      if q:sub(1, #prefix) == prefix then
        local rest = q:sub(#prefix + 1)
        local space = rest:find(" ", 1, true)
        if s == n and (rest == "" or rest:sub(1, 1) == " ") then
          return trim(rest)
        end
        local ending = rest:sub(1, (space or (#rest + 1)) - 1)
        if (utf8.len(ending) or 99) <= 4 then
          if space then return trim(rest:sub(space + 1)) end
          return ""
        end
      end
    end
  end
  return q
end

-- Убирает из фразы слово с именем компьютера: «статус опенкода робот» → «статус опенкода».
local function without_computer(t, target)
  local n = norm(target.name)
  if n == "" then return t end
  local stem = name_stem(n)
  local words = {}
  local dropped = false
  for w in t:gmatch("%S+") do
    local drop = (w == n)
    if not drop and stem and w:sub(1, #stem) == stem then drop = true end
    if drop then dropped = true else words[#words + 1] = w end
  end
  local joined = dropped and trim(table.concat(words, " ")) or t
  if joined == t then
    local i, j = t:find(n, 1, true)
    if i then
      joined = trim((t:sub(1, i - 1) .. " " .. t:sub(j + 1)):gsub("%s+", " "))
    end
  end
  -- «статус опенкода на роботе» → «статус опенкода»: убираем предлог, оставшийся без имени.
  for _, prep in ipairs({ "на", "у", "для", "с", "в", "во", "про" }) do
    joined = joined:gsub("^" .. prep .. "%s+", "")
    joined = joined:gsub("%s+" .. prep .. "$", "")
  end
  return trim(joined)
end

-- Компьютер для команды: названный в фразе, иначе единственный; при нескольких
-- без имени — просим назвать компьютер.
local function pick_target(list, matched)
  if matched then return matched end
  if #list == 1 then return list[1] end
  if #list == 0 then return nil, need_config() end
  return nil, "На каком компьютере? Доступны: " .. list_names(list) .. ". Назовите компьютер в начале фразы, например: «" .. list[1].name .. ", опенкод, ваш вопрос»."
end

local function command(text)
  local t = norm(text)
  if t == "" then return nil end
  local list = parse_computers()
  local multiple = #list > 1
  local matched = match_computer(t, list)
  local t_cmd = t
  if matched then
    local stripped = strip_leading_name(t, matched)
    if stripped then t_cmd = stripped end
  end
  local t_bare = matched and without_computer(t, matched) or t

  if STATUS_PHRASES[t_cmd] or STATUS_PHRASES[t_bare] then
    if #list == 0 then return need_config() end
    if matched then return status_one(matched, multiple) end
    if #list == 1 then return status_one(list[1], false) end
    local parts = {}
    for _, c in ipairs(list) do parts[#parts + 1] = status_one(c, true) end
    return table.concat(parts, " ")
  end

  if CANCEL_PHRASES[t_cmd] or CANCEL_PHRASES[t_bare] then
    if #list == 0 then return need_config() end
    local target = matched or (active and active.target) or (#list == 1 and list[1] or nil)
    if target then return cancel_request(target, multiple) end
    local parts = {}
    for _, c in ipairs(list) do parts[#parts + 1] = cancel_request(c, true) end
    return table.concat(parts, " ")
  end

  if RESET_PHRASES[t_cmd] or RESET_PHRASES[t_bare] then
    if #list == 0 then return need_config() end
    local target, why = pick_target(list, matched)
    if not target then return why end
    return reset_chat(target, multiple)
  end

  if LAST_PHRASES[t_cmd] or LAST_PHRASES[t_bare] then
    if #list == 0 then return need_config() end
    local target, why = pick_target(list, matched)
    if not target then return why end
    return last_answer(target, multiple)
  end

  local hit_trigger, q = match_trigger(t_cmd)
  if not hit_trigger and t_bare ~= t_cmd then
    hit_trigger, q = match_trigger(t_bare)
  end
  if hit_trigger then
    if q == "" then
      return "Слушаю. Скажите: Опенкод, ваш вопрос."
    end
    if #list == 0 then
      return "Не удалось передать запрос Опенкоду: не настроен ни один компьютер. Добавьте компьютер в настройках плагина."
    end
    local target, why = pick_target(list, matched)
    if not target then return why end
    q = strip_question_target(q, target)
    if q == "" then
      return "Слушаю. Скажите: Опенкод, ваш вопрос."
    end
    local id, err = submit(q, target, { source = "command" })
    if not id then
      return "Не удалось передать запрос Опенкоду: " .. tostring(err)
    end
    local on = on_phrase(target, multiple)
    return "Передал вопрос Опенкоду" .. on .. ". Отвечу, когда будет готово."
  end
  return nil
end

local function tool_opencode_ask(args)
  local a = type(args) == "table" and args or {}
  local prompt = trim(a.prompt or "")
  if prompt == "" then return "Пустой запрос." end
  local list = parse_computers()
  local multiple = #list > 1
  if #list == 0 then return need_config() end
  local target = nil
  local explicit = trim(a.computer)
  if explicit ~= "" then
    target = find_by_name(list, explicit)
    if not target then
      return "Компьютер «" .. explicit .. "» не найден. Доступны: " .. list_names(list) .. "."
    end
  elseif #list == 1 then
    target = list[1]
  else
    return "Настроено несколько компьютеров (" .. list_names(list) .. "). Укажите параметр computer — имя компьютера из настроек."
  end
  local id, err = submit(prompt, target, { source = "tool", new_session = a.new_session == true })
  if not id then
    return "Не удалось передать запрос Опенкоду: " .. tostring(err)
  end
  local data = wait_result(target, id, WAIT_TOOL_MS)
  if data then
    local st = tostring(data.status or "")
    if st == "done" then
      stop_polling()
      jarvis.status("Готов")
      local ans = clean_for_voice(data.answer, TOOL_MAX)
      if ans == "" then ans = "Опенкод ответил, но в ответе только код или разметка." end
      return ans
    elseif st == "error" then
      stop_polling()
      jarvis.status("Готов")
      local msg = clean_for_voice(data.error or "неизвестная ошибка", 300)
      if msg == "" then msg = "неизвестная ошибка" end
      return "Опенкод не смог ответить: " .. msg
    elseif st == "cancelled" then
      stop_polling()
      jarvis.status("Готов")
      return "Запрос к Опенкоду отменён."
    end
  end
  -- Ещё думает: опрос продолжится по таймеру, ответ придёт голосом.
  return "Опенкод ещё работает над задачей. Ответ придёт отдельным голосовым сообщением."
end

local function update_status()
  jarvis.status(#parse_computers() > 0 and "Готов" or "Добавьте компьютер в настройках плагина")
end

local function on_event(ev)
  if type(ev) ~= "table" then return end
  local ty = tostring(ev.type or "")
  if ty == "dialog.ended" then
    in_dialog = false
    if pending_say then
      local p = pending_say
      pending_say = nil
      if p.text and p.text ~= "" and jarvis.now() <= (p.expires or 0) then
        pcall(jarvis.say, p.text)
      end
    end
  elseif ty == "dialog.listening" or ty == "dialog.thinking" or ty == "dialog.speaking_start" then
    in_dialog = true
  end
end

return {
  init = function()
    in_dialog = false
    pending_say = nil
    update_status()
  end,

  configure = function()
    stop_polling()
    pending_say = nil
    update_status()
  end,

  command = command,

  on_event = on_event,

  tools = {
    {
      name = "opencode_ask",
      description = "Передаёт вопрос или задачу OpenCode на компьютере пользователя и возвращает ответ. Используйте, когда пользователь просит спросить OpenCode, поручить задачу OpenCode или получить его помощь. Если настроено несколько компьютеров, обязательно укажите computer — имя компьютера из настроек. Запрос выполняется в отдельной рабочей папке OpenCode; ответ может занять несколько секунд. Если OpenCode не успел ответить за 12 секунд, инструмент вернёт сообщение, что ответ придёт отдельным голосовым сообщением.",
      parameters = {
        type = "object",
        properties = {
          prompt = {
            type = "string",
            description = "Текст вопроса или задачи для OpenCode",
          },
          computer = {
            type = "string",
            description = "Имя компьютера из настроек плагина (например, «Робот»). Обязательно, если настроено несколько компьютеров.",
          },
          new_session = {
            type = "boolean",
            description = "true — начать новый разговор с OpenCode, не продолжая предыдущий",
          },
        },
        required = { "prompt" },
      },
      handler = tool_opencode_ask,
    },
  },
}
