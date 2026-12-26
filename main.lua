-- OpenCode: голосовая связь колонки YaJarvis с OpenCode на ПК.
-- Связка с сервисом jarvis-opencode-bridge на ПК (Node.js, порт 8766, токен в заголовке X-Token).
-- Голосовые команды работают без LLM; для LLM-режима есть инструмент opencode_ask.

local POLL_MS = 700
local MAX_WAIT_MS = 300000
local VOICE_MAX = 560
local TOOL_MAX = 1800
local WAIT_TOOL_MS = 12000

local active = nil -- { id = "...", timer = <id>, started = <ms>, source = "command"|"tool", failures = 0 }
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

local function base_url()
  local u = trim(jarvis.settings.pc_url)
  u = u:gsub("/+$", "")
  if u == "" then u = "http://192.168.0.135:8766" end
  return u
end

local function token()
  return trim(jarvis.settings.token)
end

local function configured()
  return base_url() ~= "" and token() ~= ""
end

-- Вызов сервиса на ПК. Возвращает (data, nil) или (nil, error_text).
local function call(action, method, body, timeout_ms)
  if not configured() then
    return nil, "не указан адрес или токен сервиса на ПК"
  end
  local url = base_url() .. "/" .. action
  local opts = {
    method = method or "GET",
    headers = {
      ["X-Token"] = token(),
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
  local status = type(resp) == "table" and resp.status or "?"
  return nil, msg or ("HTTP " .. tostring(status))
end

local function ping()
  return call("ping", "GET", nil, 4000)
end

local function ask(text, new_session)
  return call("ask", "POST", { text = text, new_session = new_session == true }, 5000)
end

local function result(id)
  return call("result?id=" .. jarvis.urlencode(id), "GET", nil, 5000)
end

local function wait_result(id, timeout_ms)
  return call("wait?id=" .. jarvis.urlencode(id) .. "&timeout_ms=" .. tostring(timeout_ms), "GET", nil, timeout_ms + 3000)
end

local function cancel_remote()
  return call("cancel", "POST", {}, 4000)
end

local function reset_remote()
  return call("reset", "POST", {}, 4000)
end

local function last_remote()
  return call("last", "GET", nil, 4000)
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

local function start_polling(id, source)
  stop_polling()
  active = { id = id, started = jarvis.now(), source = source or "command", failures = 0 }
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
    if jarvis.now() - active.started > MAX_WAIT_MS then
      stop_polling()
      jarvis.status("Готов")
      say_when_possible("Опенкод слишком долго не отвечает. Запрос отменён.")
      return
    end
    local data = result(job_id)
    if not active or active.id ~= job_id then return end
    if not data then
      active.failures = (active.failures or 0) + 1
      if active.failures >= 5 then
        stop_polling()
        jarvis.status("Готов")
        say_when_possible("Потерял связь с сервисом Опенкода на компьютере.")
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
      say_when_possible("Опенкод не смог ответить: " .. msg)
    elseif st == "cancelled" then
      say_when_possible("Запрос к Опенкоду отменён.")
    else
      say_when_possible("Опенкод вернул неожиданный ответ.")
    end
  end

  next_poll(POLL_MS)
end

local function submit(text, opts)
  opts = opts or {}
  local prompt = trim(text)
  if prompt == "" then return nil, "пустой запрос" end
  if not configured() then return nil, "не указан адрес или токен сервиса на ПК" end
  stop_polling()
  pending_say = nil
  local data, err = ask(prompt, opts.new_session == true)
  if not data then return nil, tostring(err) end
  if not data.id then return nil, "сервис не вернул номер запроса" end
  start_polling(data.id, opts.source)
  return data.id, nil
end

local function status()
  local data, err = ping()
  if not data then
    return "Опенкод не отвечает: " .. tostring(err)
  end
  if data.busy then
    return "Опенкод на связи и сейчас думает над запросом."
  end
  return "Опенкод на связи."
end

local function cancel_request()
  stop_polling()
  pending_say = nil
  local data, err = cancel_remote()
  if not data then
    return "Не удалось связаться с сервисом Опенкода: " .. tostring(err)
  end
  if data.cancelled then
    return "Отменил запрос к Опенкоду."
  end
  return "Сейчас нет активных запросов к Опенкоду."
end

local function reset_chat()
  stop_polling()
  pending_say = nil
  local data, err = reset_remote()
  if not data then
    return "Не удалось связаться с сервисом Опенкода: " .. tostring(err)
  end
  return "Начал новый разговор с Опенкодом."
end

local function last_answer()
  local data, err = last_remote()
  if not data then
    return "Не удалось связаться с сервисом Опенкода: " .. tostring(err)
  end
  local st = tostring(data.status or "")
  if st == "none" or st == "idle" or st == "" then
    return "Опенкод ещё ничего не отвечал."
  end
  if st == "pending" or st == "queued" then
    return "Опенкод ещё думает над запросом."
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
    return "Последний запрос к Опенкоду завершился ошибкой: " .. msg
  end
  if st == "cancelled" then
    return "Последний запрос к Опенкоду был отменён."
  end
  return "Опенкод ещё ничего не отвечал."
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

local function command(text)
  local t = norm(text)
  if t == "" then return nil end
  -- Распознавание речи часто слышит «опенкод» как «опенкол» / «опен кол» — приводим к каноническому виду.
  t = t:gsub("опенкол", "опенкод"):gsub("опен кол", "опен код")
  if STATUS_PHRASES[t] then return status() end
  if CANCEL_PHRASES[t] then return cancel_request() end
  if RESET_PHRASES[t] then return reset_chat() end
  if LAST_PHRASES[t] then return last_answer() end
  local matched, q = match_trigger(t)
  if matched then
    if q == "" then
      return "Слушаю. Скажите: Опенкод, ваш вопрос."
    end
    local id, err = submit(q, { source = "command" })
    if not id then
      return "Не удалось передать запрос Опенкоду: " .. tostring(err)
    end
    return "Передал вопрос Опенкоду. Отвечу, когда будет готово."
  end
  return nil
end

local function tool_opencode_ask(args)
  local a = type(args) == "table" and args or {}
  local prompt = trim(a.prompt or "")
  if prompt == "" then return "Пустой запрос." end
  local id, err = submit(prompt, { source = "tool", new_session = a.new_session == true })
  if not id then
    return "Не удалось передать запрос Опенкоду: " .. tostring(err)
  end
  local data = wait_result(id, WAIT_TOOL_MS)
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
  jarvis.status(configured() and "Готов" or "Укажите адрес и токен сервиса на ПК")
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

  configure = function(settings)
    stop_polling()
    pending_say = nil
    update_status()
  end,

  command = command,

  on_event = on_event,

  tools = {
    {
      name = "opencode_ask",
      description = "Передаёт вопрос или задачу OpenCode на компьютере пользователя и возвращает ответ. Используйте, когда пользователь просит спросить OpenCode, поручить задачу OpenCode или получить его помощь. Запрос выполняется в отдельной рабочей папке OpenCode; ответ может занять несколько секунд. Если OpenCode не успел ответить за 12 секунд, инструмент вернёт сообщение, что ответ придёт отдельным голосовым сообщением.",
      parameters = {
        type = "object",
        properties = {
          prompt = {
            type = "string",
            description = "Текст вопроса или задачи для OpenCode",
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
