-- ForeverHelper – Buffy (4.12.2026, místo addonu Manners): vyskakovací tlačítko, jeden klik = jedno kouzlo.
--   * nabídne: sundat debuff, který umíš (druid: Curse / Poison), z tebe nebo z party; buff sobě (druid: Mark of
--     the Wild + Thorns); buff zpátky tomu, kdo buffnul tebe; buff členům party, kterým chybí (druid: jen Mark)
--   * jen mimo boj, ne na mountu / ve vzduchu / na taxi / mrtvý; v boji se tlačítko schová (hra v boji nedovolí
--     měnit, na koho tlačítko kouzlí)
--   * kouzlo na někoho jiného: makro „/target Jméno“, „/cast Kouzlo(Rank N)“, „/targetlasttarget“ – na Forever
--     nefunguje [@unit] ani atribut unit (ověřeno addonem Manners); hodnost podle levelu cíle (hra nedá buff
--     o víc než 10 levelů vyšší, než je cíl)
--   * klávesa: Ovládání -> ForeverHelper Buffy (CLICK FHBuffButton:LeftButton), na ovladači přes ConsolePort
-- Nic se neděje samo: kouzlo sešle až tvůj klik / stisk.

local tx, pc = FH.tx, FH.pc
local B = {}
FHBuff = B   -- pro testy a /dump

local DB
B.TICK = 0.5           -- jak často přepočítat nabídku (s)
B.REFRESH = 30         -- buff, kterému zbývá míň (s), se nabídne obnovit
B.OWED_FOR = 300       -- jak dlouho nabízet „buff zpátky“ (s)
B.BACKOFF = 15         -- po chybě (daleko, není vidět) daného člověka chvíli nenabízet (s)

-- buffy podle povolání: ids = hodnosti od nejnižší, lvl = level, od kterého ji jde dát (cíl max o 10 níž);
-- party = nabízet i ostatním (jinak jen sobě); also = jiné aury, které buff nahrazují (Gift of the Wild)
B.BUFFS = {
  DRUID = {
    { key = "motw", ids = { 1126, 5232, 6756, 5234, 8907, 9884, 9885 }, lvl = { 1, 10, 20, 30, 40, 50, 60 },
      party = true, also = { 21849, 21850 } },
    { key = "thorns", ids = { 467, 782, 1075, 8914, 9756, 9910 }, lvl = { 6, 14, 24, 34, 44, 54 } },
  },
  PRIEST = {
    { key = "fort", ids = { 1243, 1244, 1245, 2791, 10937, 10938 }, lvl = { 1, 12, 24, 36, 48, 60 }, party = true,
      also = { 21562, 21564 } },
  },
  MAGE = {
    { key = "ai", ids = { 1459, 1460, 1461, 10156, 10157 }, lvl = { 1, 14, 28, 42, 56 }, party = true,
      also = { 23028 } },
  },
}
-- čím se co sundává (první známé kouzlo z řady)
B.CURES = {
  DRUID = { Curse = { 2782 }, Poison = { 8946, 2893 } },
  PRIEST = { Magic = { 527, 988 }, Disease = { 528, 552 } },
  MAGE = { Curse = { 475 } },
  PALADIN = { Poison = { 1152, 4987 }, Disease = { 1152, 4987 }, Magic = { 4987 } },
  SHAMAN = { Poison = { 526 }, Disease = { 2870 } },
}

local function now() return (GetTime and GetTime()) or 0 end
local function P(s) if DEFAULT_CHAT_FRAME then DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99ForeverHelper|r: " .. tx(s)) end end
local function myClass() local _, c = pc(UnitClass, "player"); return c end

-- ===== kouzla =====
function B.Known(id)
  if C_SpellBook and C_SpellBook.IsSpellInSpellBook then
    local ok, v = pcall(C_SpellBook.IsSpellInSpellBook, id)
    if ok and v ~= nil then return v and true or false end
  end
  local v = pc(IsSpellKnown, id) or pc(IsPlayerSpell, id)
  return v and true or false
end

function B.SpellText(id)   -- „Mark of the Wild(Rank 3)“ – makro hodnost samo nesníží jako tlačítko na liště
  local name = (C_Spell and pc(C_Spell.GetSpellName, id)) or pc(GetSpellInfo, id)
  if not name then return nil end
  local sub = C_Spell and pc(C_Spell.GetSpellSubtext, id)
  if type(sub) == "string" and sub ~= "" then return name .. "(" .. sub .. ")", name end
  return name, name
end

-- nejvyšší známá hodnost, kterou jde dát cíli s levelem tl (nil = žádná)
function B.Rank(buff, tl)
  tl = tonumber(tl) or 60
  for i = #buff.ids, 1, -1 do
    if B.Known(buff.ids[i]) and (buff.lvl[i] or 1) <= tl + 10 then return buff.ids[i] end
  end
  return nil
end

-- ===== jednotky =====
function B.FullName(unit)   -- na Forever vrací UnitName jako druhou hodnotu příjmení
  local n, s = pc(UnitName, unit)
  if type(n) ~= "string" or n == "" or n == (UNKNOWNOBJECT or "Unknown") then return nil end
  local full = (type(s) == "string" and s ~= "") and (n .. " " .. s) or n
  if full:find("[%[%];|\n]") or #full > 60 then return nil end
  return full
end

function B.Group()   -- ty + party (raid: jen tvoje skupina by šla, zatím party)
  local u = { "player" }
  local n = pc(GetNumSubgroupMembers) or 0
  for i = 1, math.min(4, n) do u[#u + 1] = "party" .. i end
  return u
end

local function usable(unit)
  if unit == "player" then return not pc(UnitIsDeadOrGhost, "player") end
  return pc(UnitExists, unit) and pc(UnitIsConnected, unit) ~= false and not pc(UnitIsDeadOrGhost, unit)
    and pc(UnitCanAssist, "player", unit) ~= false and pc(UnitIsPlayer, unit) ~= false
end

local function inRange(id, unit)
  if unit == "player" then return true end
  local r = C_Spell and pc(C_Spell.IsSpellInRange, id, unit)
  if r == false or r == 0 then return false end
  return true   -- nil = nevím -> nabídnout
end

-- má buff (kterákoli hodnost / náhrada)? vrací true/false a kolik zbývá (s, nil = bez času)
function B.HasBuff(unit, buff)
  local function chk(id)
    local a = C_UnitAuras and pc(C_UnitAuras.GetUnitAuraBySpellID, unit, id)
    if a then
      local exp = tonumber(a.expirationTime) or 0
      return true, exp > 0 and (exp - now()) or nil
    end
  end
  for _, list in ipairs({ buff.ids, buff.also or {} }) do
    for _, id in ipairs(list) do
      local has, left = chk(id)
      if has then return true, left end
    end
  end
  return false
end

-- ===== kdo buffnul mě (Forever nemá combat log -> nová aura od jiného hráče) =====
function B.ScanOwed(silent)
  local seen = B.seen or {}
  local cur = {}
  for i = 1, 40 do
    local a = C_UnitAuras and pc(C_UnitAuras.GetAuraDataByIndex, "player", i, "HELPFUL")
    if not a then break end
    local key = a.auraInstanceID or ((a.spellId or 0) .. ":" .. (a.expirationTime or 0))
    cur[key] = true
    local src = a.sourceUnit
    if not silent and not seen[key] and src and pc(UnitIsPlayer, src) and not pc(UnitIsUnit, src, "player") then
      local name = B.FullName(src)
      if name then
        DB.owed = DB.owed or {}
        DB.owed[name] = { t = time and time() or 0, lvl = pc(UnitLevel, src) }
      end
    end
  end
  B.seen = cur
end

-- jednotka podle jména (party, cíl, mouseover, jmenovky)
function B.UnitFor(name)
  local cands = { "target", "mouseover", "focus" }
  for _, u in ipairs(B.Group()) do cands[#cands + 1] = u end
  for i = 1, 40 do cands[#cands + 1] = "nameplate" .. i end
  for _, u in ipairs(cands) do
    if pc(UnitExists, u) and B.FullName(u) == name then return u end
  end
end

-- ===== co nabídnout (seřazené; první = tlačítko) =====
function B.Queue()
  local q = {}
  local cls = myClass()
  local buffs, cures = B.BUFFS[cls] or {}, B.CURES[cls] or {}
  local myLvl = pc(UnitLevel, "player") or 1
  local tnow = time and time() or 0
  local function blocked(name, key) local b = B.back[name .. "|" .. key]; return b and b > now() end
  local function add(prio, unit, name, id, why, key)
    if blocked(name, key) then return end
    q[#q + 1] = { prio = prio, unit = unit, name = name, id = id, why = why, key = key }
  end
  -- 1) debuffy, které umím sundat
  for _, u in ipairs(B.Group()) do
    if usable(u) then
      for i = 1, 40 do
        local a = C_UnitAuras and pc(C_UnitAuras.GetAuraDataByIndex, u, i, "HARMFUL")
        if not a then break end
        local list = a.dispelName and cures[a.dispelName]
        if list and a.canActivePlayerDispel ~= false then
          local id
          for _, sid in ipairs(list) do if not id and B.Known(sid) then id = sid end end
          local name = B.FullName(u)
          if id and name and inRange(id, u) then
            add(u == "player" and 0 or 0.5, u, name, id, a.dispelName .. ": " .. (a.name or "?"), "cure" .. a.dispelName)
            break
          end
        end
      end
    end
  end
  -- 2) buffy sobě
  local me = B.FullName("player")
  for _, b in ipairs(buffs) do
    local has, left = B.HasBuff("player", b)
    local id = B.Rank(b, myLvl)
    if me and id and (not has or (left and left < B.REFRESH)) then add(1, "player", me, id, has and "dochází" or "chybí ti", b.key) end
  end
  -- 3) buff zpátky tomu, kdo buffnul mě; 4) party
  local partyBuff
  for _, b in ipairs(buffs) do if b.party and not partyBuff then partyBuff = b end end
  if partyBuff then
    for name, o in pairs(DB.owed or {}) do
      if tnow - (o.t or 0) > B.OWED_FOR then
        DB.owed[name] = nil
      else
        local u = B.UnitFor(name)
        if u and usable(u) and not B.HasBuff(u, partyBuff) then
          local id = B.Rank(partyBuff, pc(UnitLevel, u) or o.lvl)
          if id and inRange(id, u) then add(2, u, name, id, "buffnul tě", partyBuff.key) end
        end
      end
    end
    for _, u in ipairs(B.Group()) do
      if u ~= "player" and usable(u) then
        local has, left = B.HasBuff(u, partyBuff)
        local name = B.FullName(u)
        local id = B.Rank(partyBuff, pc(UnitLevel, u))
        if name and id and (not has or (left and left < B.REFRESH)) and inRange(id, u) then
          add(3, u, name, id, "party", partyBuff.key)
        end
      end
    end
  end
  table.sort(q, function(a, b) return a.prio < b.prio end)
  -- stejný člověk + stejné kouzlo jen jednou (buffnul tě a je v party)
  local out, dup = {}, {}
  for _, e in ipairs(q) do
    local k = e.name .. "|" .. e.key
    if not dup[k] then dup[k] = true; out[#out + 1] = e end
  end
  return out
end

-- mám teď vůbec nabízet? (boj řeší zvlášť – tlačítko se v boji měnit nedá)
function B.CanOffer()
  if not DB or DB.off then return false end
  if pc(UnitIsDeadOrGhost, "player") or pc(UnitOnTaxi, "player") then return false end
  if pc(IsMounted) or pc(IsFlying) then return false end   -- seslání sesadí (ve vzduchu = pád)
  if pc(UnitCastingInfo, "player") or pc(UnitChannelInfo, "player") then return false end
  return true
end

-- ===== makro =====
function B.Macro(e)
  local spell = B.SpellText(e.id)
  if not spell then return nil end
  local tgt = pc(UnitExists, "target")
  if tgt and pc(UnitIsUnit, "target", e.unit) then return "/cast " .. spell end
  return "/target " .. e.name .. "\n/cast " .. spell .. "\n" .. (tgt and "/targetlasttarget" or "/cleartarget")
end

-- ===== tlačítko =====
function B.Build()
  if B.btn then return end
  local b = CreateFrame("Button", "FHBuffButton", UIParent, "SecureActionButtonTemplate")
  B.btn = b
  b:SetSize(260, 48)
  local pos = DB.pos
  b:SetPoint(pos and pos[1] or "BOTTOM", UIParent, pos and pos[1] or "BOTTOM", pos and pos[2] or 0, pos and pos[3] or 300)
  pcall(b.SetClampedToScreen, b, true)
  -- Forever: klik / klávesa = stisk dolů; bez pressAndHoldAction se při klávese nic nesešle (Manners)
  pcall(b.RegisterForClicks, b, "AnyDown")
  pcall(b.SetAttribute, b, "pressAndHoldAction", true)
  for i = 2, 5 do pcall(b.SetAttribute, b, "type" .. i, "none") end
  local bg = b:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  pcall(bg.SetColorTexture, bg, 0, 0, 0, 0.75)
  b.icon = b:CreateTexture(nil, "ARTWORK")
  b.icon:SetSize(40, 40)
  b.icon:SetPoint("LEFT", 4, 0)
  b.text = b:CreateFontString(nil, "OVERLAY", "FHFontNormal")
  b.text:SetPoint("LEFT", b.icon, "RIGHT", 8, 0)
  b.text:SetPoint("RIGHT", -6, 0)
  pcall(b.text.SetJustifyH, b.text, "LEFT")
  pcall(b.SetHighlightTexture, b, "Interface\\Buttons\\ButtonHilight-Square", "ADD")
  -- Shift + táhnout = přesunout (mimo boj); pozice se pamatuje
  pcall(b.SetMovable, b, true)
  pcall(b.RegisterForDrag, b, "LeftButton")
  b:SetScript("OnDragStart", function(self) if IsShiftKeyDown() and not InCombatLockdown() then self:StartMoving() end end)
  b:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, _, x, y = self:GetPoint()
    DB.pos = { p, x, y }
  end)
  -- těsně před kliknutím ještě jednou přepočítat (mezitím se mohl změnit cíl / buff)
  b:SetScript("PreClick", function() if not InCombatLockdown() then B.Update(true) end end)
  b:SetScript("PostClick", function() B.pressed = B.cur and { name = B.cur.name, key = B.cur.key, t = now() } end)
  b:Hide()
end

local function arm(e)
  local b = B.btn
  local m = e and B.Macro(e)
  if m == B.armed then return end
  B.armed = m
  for _, k in ipairs({ "type", "type1" }) do pcall(b.SetAttribute, b, k, m and "macro" or nil) end
  for _, k in ipairs({ "macrotext", "macrotext1" }) do pcall(b.SetAttribute, b, k, m) end
end

function B.Update(force)
  if not (DB and B.btn) then return end
  if InCombatLockdown and InCombatLockdown() then return end
  local e = B.CanOffer() and B.Queue()[1] or nil
  B.cur = e
  arm(e)
  if e and B.armed then
    local _, base = B.SpellText(e.id)
    local icon = (C_Spell and pc(C_Spell.GetSpellTexture, e.id)) or pc(GetSpellTexture, e.id) or 134400
    B.btn.icon:SetTexture(icon)
    local who = e.unit == "player" and "sobě" or e.name
    B.btn.text:SetText(tx(string.format("%s -> %s\n|cffaaaaaa%s|r", base or "?", who, e.why)))
    B.btn:Show()
  else
    B.btn:Hide()
  end
end

-- ===== události =====
local ev = CreateFrame("Frame")
B.back = {}
local acc = 0
ev:SetScript("OnUpdate", function(_, el)
  acc = acc + (el or 0)
  if acc >= B.TICK then acc = 0; B.Update() end
end)
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "UNIT_AURA", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED",
                     "UNIT_SPELLCAST_SUCCEEDED", "UI_ERROR_MESSAGE", "GROUP_ROSTER_UPDATE" }) do
  pcall(ev.RegisterEvent, ev, e)
end
ev:SetScript("OnEvent", function(_, event, a1, a2, a3)
  if event == "ADDON_LOADED" then
    if a1 ~= "ForeverHelper" then return end
    FHBuffDB = FHBuffDB or {}
    DB = FHBuffDB
    B.DB = DB
    DB.owed = DB.owed or {}
    B.Build()
  elseif not DB then
    return
  elseif event == "PLAYER_LOGIN" then
    B.ScanOwed(true)   -- buffy, co už máš, nejsou „nové“
  elseif event == "UNIT_AURA" then
    if a1 == "player" then B.ScanOwed() end
  elseif event == "PLAYER_REGEN_DISABLED" then
    -- ještě před uzamčením: tlačítko schovat a vypnout (v boji by kouzlilo na zastaralý cíl)
    if B.btn then arm(nil); B.btn:Hide() end
  elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
    local p = B.pressed
    if a1 == "player" and p and now() - p.t < 3 and DB.owed then DB.owed[p.name] = nil end
  elseif event == "UI_ERROR_MESSAGE" then
    -- daleko / není vidět / nejde: toho člověka chvíli nenabízet (jinak by tlačítko kliklo pořád na totéž)
    local p = B.pressed
    if p and now() - p.t < 2 then B.back[p.name .. "|" .. p.key] = now() + B.BACKOFF; B.pressed = nil end
  end
end)

-- /fhbuff on|off
SLASH_FHBUFF1 = "/fhbuff"
SlashCmdList = SlashCmdList or {}
SlashCmdList.FHBUFF = function(msg)
  if not DB then return end
  msg = (msg or ""):lower()
  if msg == "off" then DB.off = true elseif msg == "on" then DB.off = nil else DB.off = (not DB.off) or nil end
  P("Buffy " .. (DB.off and "vypnuté" or "zapnuté") .. " (/fhbuff on|off)")
  B.Update(true)
end
BINDING_HEADER_FHBUFF = "ForeverHelper Buffy"
_G["BINDING_NAME_CLICK FHBuffButton:LeftButton"] = "Seslat nabízený buff / dispel"
