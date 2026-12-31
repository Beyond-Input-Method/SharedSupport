-- 仓颉 / 速成：traditionalization 打开时转地区繁体，关闭时转简体。
-- 词库本身是繁体，简化器只能在开关为 true 时转换，所以用 Lua 处理反向简体。
local M = {}

local function load_opencc(filename)
    if not filename or filename == "" then
        return nil
    end
    local ok, conv = pcall(Opencc, filename)
    if ok then
        return conv
    end
    log.error("hant_charset_filter: failed to load " .. filename)
    return nil
end

function M.init(env)
    local config = env.engine.schema.config
    local ns = env.name_space:gsub("^%*", "")
    env.option_name = config:get_string(ns .. "/option_name") or "traditionalization"
    local trad_cfg = config:get_string(ns .. "/traditional_opencc") or "t2hk.json"
    local simp_cfg = config:get_string(ns .. "/simplified_opencc") or "t2s.json"
    env.trad = load_opencc(trad_cfg)
    env.simp = load_opencc(simp_cfg)
end

function M.func(input, env)
    local traditional = env.engine.context:get_option(env.option_name)
    local conv = traditional and env.trad or env.simp
    for cand in input:iter() do
        if conv then
            local converted = conv:convert(cand.text)
            if converted and converted ~= "" and converted ~= cand.text then
                yield(cand:to_shadow_candidate(cand.type, converted, cand.comment))
            else
                yield(cand)
            end
        else
            yield(cand)
        end
    end
end

function M.fini(env)
    env.trad = nil
    env.simp = nil
end

return M
