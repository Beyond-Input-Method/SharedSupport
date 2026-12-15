-- 原生候选分数叠加有限的只读学习加分，分批排序并按需分页。
local M = {}
local single_key_initials = { ["2"] = "bc", ["3"] = "df", ["6"] = "mn" }
local batch_size = 80
local scan_size = 128

-- 编号只在各自词典中有效。读取当前主表的真实编号，避免依赖构建时的音节顺序。
local function syllable_ids(memory)
  local ids = {}
  local id = 0
  while true do
    local code = Code()
    code:push(id)
    local syllable = memory:decode(code)[1]
    if not syllable or syllable == "" then return ids end
    ids[syllable] = id
    id = id + 1
  end
end

-- 只转换独立简码库的词条，交回主翻译器原生学习、撤销及删除。
local function primary_phrase(cand, env)
  if not env.ids then return cand end
  local entry = DictEntry()
  entry.text = cand.text
  local original = cand:get_genuine():to_phrase()
  if not original then return nil end
  entry.weight = original.weight
  local code = entry.code
  local reading = cand.comment
  if not reading or not reading:match("^[a-z][a-z_]*$") then return nil end
  for syllable in reading:gmatch("[^_]+") do
    local id = env.ids[syllable]
    if not id then return nil end
    code:push(id)
  end
  entry.code = code
  entry.comment = reading:gsub("([a-z])[a-z]*_?", "%1")
  entry.preedit = cand.preedit
  local phrase = Phrase(env.learning, cand.type, cand.start, cand._end, entry)
  phrase.quality = cand.quality
  return phrase:toCandidate()
end

function M.init(env)
  -- LuaMemory 未注册 memorize 回调，只读查询主用户词库。
  env.learning = Memory(env.engine, env.engine.schema, "translator")
  env.primary = Component.ScriptTranslator(env.engine, "translator", "script_translator")
  local ok, mixed = pcall(function()
    env.mixed_schema = Schema("bim_t9_mixed")
    local config = env.mixed_schema.config
    if config:get_string("translator/dictionary") == "bim_t9_abbrev" then
      env.ids = syllable_ids(env.learning)
    end
    config:set_bool("translator/enable_user_dict", false)
    -- 与主通道对齐基础分；系统词频、简拼可信度和匹配长度由原生翻译器计算。
    local quality = env.engine.schema.config:get_double("translator/initial_quality") or 0
    env.initial_quality = quality
    config:set_double("translator/initial_quality", quality)
    return Component.ScriptTranslator(env.engine, env.mixed_schema,
                                      "translator", "script_translator")
  end)
  env.mixed = ok and mixed or nil
  if not ok then log.warning("九键补词初始化失败，保留主通道: " .. tostring(mixed)) end
end

function M.fini(env)
  env.ids = nil
  env.learning = nil
  env.primary = nil
  env.mixed = nil
  env.mixed_schema = nil
end

-- 加分同时依赖提交次数和原生动态权重，记录衰减后自然回落。
-- 上限 1.5；20 次为平滑尺度；动态概率达到 0.1 时不再放大。
local function learning_bonus(cand, memory)
  local phrase = cand:get_genuine():to_phrase()
  if not phrase or not memory then return 0 end
  local code = table.concat(memory:decode(phrase.code), " ")
  if code == "" or not memory:user_lookup(code, false) then return 0 end
  for entry in memory:iter_user() do
    if entry.text == cand.text and entry.commit_count > 0 and
        entry.custom_code:gsub("%s+$", "") == code then
      local probability = math.exp(math.min(entry.weight, 0))
      return 1.5 * (1 - math.exp(-entry.commit_count / 20)) *
          math.min(probability / 0.1, 1)
    end
  end
  return 0
end

-- 主通道的语言模型只更新 weight，quality 仍是上下文评分前的值。
-- 仅为首个全拼单音节恢复正向加分，沿用原生全码长度分 1，不修改候选本身。
local function first_quality(cand, input, initial)
  local genuine = cand:get_genuine()
  if (genuine.type ~= "phrase" and genuine.type ~= "user_phrase") or
      cand.start ~= 0 or cand._end ~= #input or #cand.comment ~= #input or
      not cand.comment:match("^[a-z]+$") then return cand.quality end
  local phrase = genuine:to_phrase()
  if not phrase or not phrase.weight then return cand.quality end
  return math.max(cand.quality, math.exp(phrase.weight) + initial + 1)
end

function M.func(input, seg, env)
  local primary = env.primary:query(input, seg)
  local iter, state = function() return nil end, nil
  if primary then iter, state = primary:iter() end
  local extra_initials = single_key_initials[input]
  if extra_initials and env.engine.context.input ~= input then extra_initials = nil end
  local mixed_iter, mixed_state
  if env.mixed and (extra_initials or (#input >= 2 and input:match("^[2-9]+$"))) then
    local ok, mixed = pcall(function() return env.mixed:query(input, seg) end)
    if not ok then log.warning("九键补词查询失败，保留主通道: " .. tostring(mixed)) end
    if ok and mixed then mixed_iter, mixed_state = mixed:iter() end
  end
  local seen, primary_texts = {}, {}
  local function valid_supplement(cand)
    local kind = cand:get_genuine().type
    local initial = extra_initials and cand.comment:match("^[a-z]")
    return (not extra_initials or (initial and extra_initials:find(initial, 1, true))) and
        (kind == "phrase" or kind == "completion" or kind == "user_phrase") and
        cand.start == seg.start and cand._end == seg._end
  end
  if extra_initials or not mixed_iter then
    for cand in iter, state do
      seen[cand.text] = true
      yield(cand)
    end
    if mixed_iter then
      for cand in mixed_iter, mixed_state do
        if valid_supplement(cand) and not seen[cand.text] then
          local converted = primary_phrase(cand, env)
          if converted then
            seen[cand.text] = true
            yield(converted)
          end
        end
      end
    end
    return
  end

  -- 原生翻译器含匹配类型优先级，候选流不保证按 quality 递减。
  -- 两路各读有限批次后稳定排序，避免先读取全部候选才能显示首屏。
  local first_batch = true
  local primary_done, mixed_done = false, false
  while not primary_done or not mixed_done do
    local batch = {}
    local function collect(next_cand, source_state, source, accept)
      local accepted = 0
      for _ = 1, scan_size do
        local cand = next_cand(source_state)
        if not cand then return true end
        if not seen[cand.text] and (not accept or accept(cand)) then
          if source == 2 then cand = primary_phrase(cand, env) end
          if cand then
            accepted = accepted + 1
            if source == 1 then
              primary_texts[cand.text] = true
            elseif not primary_texts[cand.text] then
              local bonus = learning_bonus(cand, env.learning)
              if bonus > 0 then
                -- 使用影子候选，重复刷新时不会累加到原生候选的 quality 上。
                local shadow = ShadowCandidate(cand, cand.type, cand.text, cand.comment)
                shadow.quality = cand.quality + bonus
                cand = shadow
              end
            end
            local quality = cand.quality
            if first_batch and source == 1 and accepted == 1 then
              quality = first_quality(cand, input, env.initial_quality)
            end
            batch[#batch + 1] = {candidate = cand, quality = quality, source = source, order = #batch + 1}
            if accepted >= batch_size then break end
          end
        end
      end
      return false
    end
    if not primary_done then primary_done = collect(iter, state, 1) end
    if not mixed_done then mixed_done = collect(mixed_iter, mixed_state, 2, valid_supplement) end
    first_batch = false
    table.sort(batch, function(a, b)
      if a.quality ~= b.quality then
        return a.quality > b.quality
      end
      if a.source ~= b.source then return a.source < b.source end
      return a.order < b.order
    end)
    for _, item in ipairs(batch) do
      local cand = item.candidate
      if not seen[cand.text] then
        seen[cand.text] = true
        yield(cand)
      end
    end
  end
end

return M
