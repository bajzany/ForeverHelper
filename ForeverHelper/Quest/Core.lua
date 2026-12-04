-- QuestAdvisor: radí, který quest dělat dál – nejrychlejší levelování (XP za minutu) nebo nejbližší.
-- Data (questy, NPC, souřadnice, XP) čte z Questie (moduly přes QuestieLoader), vzdálenosti přes knihovnu
-- HereBeDragons, kterou Questie přibaluje. Nic neklikne samo: jen ukazuje; „Na mapě“ otevře mapu
-- a dá na místo špendlík (1 stisk = 1 akce).

-- písmo ve hře neumí háčky a čárky nad e/u/… -> přepis bez nich (Common.lua); panel questů přísně (ani „…“ „–“ „·“)
local function tx(s) return FH.tx(s, true) end

-- klávesy (Nastavení -> Klávesy -> AddOns -> Quest Advisor); na Decku se namapují ve Steam Input
BINDING_HEADER_QUESTADVISOR = "Quest Advisor"
BINDING_NAME_QUESTADVISOR_TOGGLE = tx("Panel questů: skrýt (sbalit) / zobrazit")
BINDING_NAME_QUESTADVISOR_NEXT = tx("Další quest v seznamu")
BINDING_NAME_QUESTADVISOR_PREV = tx("Předchozí quest v seznamu")
BINDING_NAME_QUESTADVISOR_MAP = tx("Vybraný quest na mapě")
BINDING_NAME_QUESTADVISOR_SORT = tx("Řazení: nejlepší (blízko + XP) / nejblíž")
BINDING_NAME_QUESTADVISOR_ARROW = tx("Šipka uprostřed obrazovky zap / vyp")
BINDING_NAME_QUESTADVISOR_CLEAR = tx("Zrušit výběr questu")
BINDING_NAME_QUESTADVISOR_MENU = tx("Nabídka k vybranému questu (opustit, skrýt…)")
BINDING_NAME_QUESTADVISOR_VOICE = tx("Přehrát / zastavit český dabing vybraného questu")

local QA = {}
QuestAdvisor = QA   -- pro testy a /dump

-- odhady času v sekundách (laditelné): běh 7 yd/s, na mountu podle naměřené rychlosti
QA.RUN = 7
QA.T_TALK = 10     -- vzít / odevzdat quest u NPC
QA.T_KILL = 25     -- jeden mob (boj + najít dalšího)
QA.T_ITEM = 35     -- jeden předmět z dropu (ne každý mob ho dá)
QA.T_OBJ = 20      -- objekt na zemi / použít předmět
QA.T_AREA = 30     -- dojít na místo / jiný cíl
QA.ROWS = 6
QA.SPAWN_MAX = 200 -- víc bodů jednoho NPC/objektu nepočítat (výkon)
QA.TAKE_MAX = 40   -- questy k vzetí: celé úkoly počítat jen u tolika nejbližších zadavatelů
QA.LIST_EVERY = 2  -- přepočet seznamu (s), jen když je panel vidět
QA.ARROW_EVERY = 0.1

local SORTS = { "best", "near" }
local SORT_LABEL = { xp = "nejrychlejší XP", near = "nejblíž" }

local DB
-- sel = index vybraného řádku, 0 = nic vybráno (3.12.: výběr jde zrušit, pak není ani velká šipka)
local state = { list = {}, sel = 0, listT = -99, arrowT = 0, dirty = true, why = nil }
QA.state = state

-- ===== data questů =====
-- 3.12.: vlastní data (QData.lua = QAData, vytažené z QuestieDB skriptem quest/extract_questie.py), Questie
-- není potřeba. Questie (když ho někdo má) se použije jen navíc: zaměření questu v jeho trackeru, jeho menu.

-- modul Questie (jen pro volitelnou spolupráci; bez Questie nil)
local function mod(name)
  local L = _G.QuestieLoader
  if not (L and L.ImportModule) then return nil end
  local ok, m = pcall(L.ImportModule, L, name)
  return ok and m or nil
end
QA.mod = mod

-- QAData pro frakci a povolání hráče: data jsou pro Alliance/Warrior, rozdíly ostatních v fx (frakce) a cx
-- (povolání v rámci frakce) – opravy QuestieDB se podle nich liší. Sloučí se jednou (po přihlášení).
local QD
function QA.Data()
  if QD then return QD end
  local D = _G.QAData
  if not (D and D.q) then return nil end
  local fac = UnitFactionGroup and UnitFactionGroup("player")
  if not fac then return nil end   -- před přihlášením frakci ještě nevíme
  local letter = fac == "Horde" and "H" or "A"
  local cls = UnitClass and select(2, UnitClass("player"))
  if letter == "H" and D.fx and D.fx.H then
    for k, t in pairs(D.fx.H) do
      if D[k] then for id, v in pairs(t) do D[k][id] = v end end
    end
  end
  local cx = D.cx and D.cx[letter]
  if cx and cls and cx[cls] then for id, v in pairs(cx[cls]) do D.q[id] = v end end
  D.fx, D.cx = nil, nil
  D.letter, D.enemy = letter, letter == "H" and "A" or "H"
  QD = D
  return QD
end

function QA.Ready()
  return QA.Data() ~= nil
end

-- světové souřadnice (yardy) jako knihovna HereBeDragons, kterou dřív půjčovalo Questie: x = vec.y, y = vec.x
-- z C_Map.GetWorldPosFromMapPos (na východ / na jih se zmenšují), instance = kontinent
function QA.WorldPos(map, x, y)
  if not (C_Map and C_Map.GetWorldPosFromMapPos and CreateVector2D) then return nil end
  local ok, inst, v = pcall(C_Map.GetWorldPosFromMapPos, map, CreateVector2D(x, y))
  if not (ok and v and v.GetXY) then return nil end
  local vx, vy = v:GetXY()
  return vy, vx, inst
end

-- hráč: UnitPosition vrací (y, x, z, instance) – stejné osy jako WorldPos; v instanci nic
function QA.PlayerPos()
  if not UnitPosition then return nil end
  local y, x, _, inst = UnitPosition("player")
  if not (x and y) then return nil end
  return x, y, inst
end

-- směr od (ox, oy) k (dx, dy): 0 = sever, proti směru hodinek (jako GetPlayerFacing); stejně jako HereBeDragons
function QA.WorldVector(ox, oy, dx, dy)
  local ddx, ddy = dx - ox, dy - oy
  if ddx == 0 and ddy == 0 then return nil end
  local a = math.atan2(-ddx, ddy)
  if a > 0 then a = 2 * math.pi - a else a = -a end
  return a, math.sqrt(ddx * ddx + ddy * ddy)
end

-- body ze spawnů {[areaId] = {{x, y}, …}} (x, y v 0–100 v zóně) -> světové souřadnice
-- { wx, wy, instance, uiMapId, x, y }; počítá se jednou pro každý NPC/objekt (cache)
local wcache = {}
QA.wcache = wcache
function QA.Points(key, spawns)
  local c = wcache[key]
  if c then return c end
  c = {}
  local D = QA.Data()
  if D and type(spawns) == "table" then
    for area, list in pairs(spawns) do
      local map = D.area and D.area[area]
      if map and type(list) == "table" then
        for _, p in ipairs(list) do
          if #c >= QA.SPAWN_MAX then break end
          local x, y = p[1], p[2]
          if x and y and x >= 0 and y >= 0 then
            local wx, wy, inst = QA.WorldPos(map, x / 100, y / 100)
            if wx then c[#c + 1] = { wx, wy, inst, map, x, y } end
          end
        end
      end
    end
  end
  wcache[key] = c
  return c
end

-- nejbližší bod ze seznamu (jen na stejném kontinentu / instanci); best = { d2, p } se doplňuje
function QA.Nearest(points, px, py, pinst, best)
  best = best or {}
  for _, p in ipairs(points or {}) do
    if p[3] == pinst then
      local dx, dy = p[1] - px, p[2] - py
      local d2 = dx * dx + dy * dy
      if not best.d2 or d2 < best.d2 then best.d2, best.p = d2, p end
    end
  end
  return best
end

-- cíle = seznam { pts = body, name = jméno }; QAData: q.s / q.f = {NPC…}, {objekty…}; n/o = { n = jméno, sp = spawny,
-- fr = komu je NPC přátelské "A" / "H" / "AH" }
local function addNPC(out, id, friendlyOnly)
  local D = QA.Data()
  local n = D and D.n[id]
  -- jako Questie: zadavatel/odevzdání jen u NPC, které není přátelské jen druhé frakci
  if n and not (friendlyOnly and n.fr == D.enemy) then
    out[#out + 1] = { pts = QA.Points("n" .. id, n.sp), name = n.n, rare = (n.rk == 2 or n.rk == 4) }
  end
end
local function addObject(out, id)
  local D = QA.Data()
  local o = D and D.o[id]
  if o then out[#out + 1] = { pts = QA.Points("o" .. id, o.sp), name = o.n } end
end

local function people(t, out)
  out = out or {}
  for _, id in ipairs((t and t[1]) or {}) do addNPC(out, id, true) end
  for _, id in ipairs((t and t[2]) or {}) do addObject(out, id) end
  return out
end
function QA.StarterTargets(q) return people(q.s) end
function QA.FinisherTargets(q) return people(q.f) end

-- kolik kusů úkolu: databáze počet často nemá (ten zná až quest log) -> u mobů a předmětů typicky 8
QA.DEFAULT_COUNT = 8
local function count(v, default)
  return math.min(20, tonumber(v) or default)
end

-- 4.12.: víc zdrojů jednoho úkolu (předmět padá z víc mobů, kill credit) -> běžné moby před vzácnými:
-- rare / rare elite (QData n.rk 4 / 2, např. Snarlflare u Underbelly Scales) jen když jiný zdroj není
function QA.PreferCommon(t)
  if #t < 2 then return t end
  local common = {}
  for _, x in ipairs(t) do if not x.rare then common[#common + 1] = x end end
  return #common > 0 and common or t
end

-- úkoly z dat podle druhu, v pořadí jako hra: monster (moby, pak kill credit), object, item; každý = cíle
local function dataGoals(q)
  local o = q.o or {}
  local g = { monster = {}, object = {}, item = {} }
  for _, c in ipairs(o[1] or {}) do
    local t = {}; addNPC(t, c[1]); g.monster[#g.monster + 1] = { t = t, n = c[2], cost = QA.T_KILL }
  end
  for _, c in ipairs(o[5] or {}) do
    local t = {}
    for _, n in ipairs(c[1] or {}) do addNPC(t, n) end
    g.monster[#g.monster + 1] = { t = QA.PreferCommon(t), n = c[2], cost = QA.T_KILL }
  end
  for _, c in ipairs(o[2] or {}) do
    local t = {}; addObject(t, c[1]); g.object[#g.object + 1] = { t = t, n = c[2] or 1, cost = QA.T_OBJ }
  end
  local D = QA.Data()
  for _, c in ipairs(o[3] or {}) do
    local t, it = {}, D and D.i[c[1]]
    if it then
      for _, n in ipairs(it.d or {}) do addNPC(t, n) end
      for _, ob in ipairs(it.od or {}) do addObject(t, ob) end
    end
    g.item[#g.item + 1] = { t = QA.PreferCommon(t), n = c[2], cost = QA.T_ITEM }
  end
  return g
end

local function trigger(q, id, out)
  if q.te and type(q.te[2]) == "table" then
    out[#out + 1] = { pts = QA.Points("t" .. id, q.te[2]), name = q.te[1] }
    return true
  end
end

local function append(out, list) for _, x in ipairs(list) do out[#out + 1] = x end end

-- cíle úkolů z dat (quest ještě nemáš, nebo hra úkoly v logu nevrátila): cíle a odhad času na všechny úkoly
function QA.RawObjectives(q, id)
  local out, cost = {}, 0
  local g = dataGoals(q)
  for _, kind in ipairs({ "monster", "object", "item" }) do
    for _, x in ipairs(g[kind]) do
      append(out, x.t)
      cost = cost + x.cost * count(x.n, kind == "object" and 1 or QA.DEFAULT_COUNT)
    end
  end
  if trigger(q, id, out) then cost = cost + QA.T_AREA end
  return out, cost
end

local LOG_COST = { monster = "T_KILL", item = "T_ITEM", object = "T_OBJ", event = "T_AREA" }

-- nesplněné úkoly questu v logu: postup z hry (C_QuestLog.GetQuestObjectives), místa z dat – n-tý úkol
-- daného druhu v logu = n-tý úkol toho druhu v datech
function QA.LogObjectives(q, id)
  local objs = C_QuestLog and C_QuestLog.GetQuestObjectives and C_QuestLog.GetQuestObjectives(id)
  if type(objs) ~= "table" or #objs == 0 then return QA.RawObjectives(q, id) end
  local g, used = dataGoals(q), { monster = 0, object = 0, item = 0 }
  local out, cost, open = {}, 0, false
  for _, ob in ipairs(objs) do
    local kind = ob.type
    local x
    if g[kind] then used[kind] = used[kind] + 1; x = g[kind][used[kind]] end
    if not ob.finished then
      open = true
      local left = math.max(1, (tonumber(ob.numRequired) or 1) - (tonumber(ob.numFulfilled) or 0))
      cost = cost + (QA[LOG_COST[kind] or "T_AREA"] or QA.T_AREA) * math.min(20, left)
      local n0 = #out
      if x then append(out, x.t)
      elseif kind == "event" then trigger(q, id, out) end
      -- 4.12.: k cíli i co tam dělat („SEBRAT Underbelly Whelp Scale 0/6“) – řádek panelu (QA.GoalText)
      for k = n0 + 1, #out do out[k].goal = { kind = kind, text = QA.ObjText(ob) } end
    end
  end
  -- úkoly nejdou spárovat (data jinak než hra) -> aspoň všechna místa z dat
  if open and #out == 0 then return QA.RawObjectives(q, id) end
  return out, cost
end

-- postup questu v logu krátce (4.12., řádek PŘIPRAVENO v režimu Dungeon): nesplněné úkoly „Deviate Hide 3/20“,
-- splněné se vynechají; nil = hra postup nedala
-- jeden úkol ze hry jako „Deviate Hide 3/20“ (text hry bez čísel + čísla zvlášť)
local function objText(ob)
  local need, have = tonumber(ob.numRequired), tonumber(ob.numFulfilled)
  local t = type(ob.text) == "string" and ob.text or ""
  t = t:gsub("^%s*%d+%s*/%s*%d+%s*", ""):gsub(":%s*%d+%s*/%s*%d+%s*$", "")   -- „3/20 Hide“ i „Hide: 3/20“
  if t == "" then t = "úkol" end
  if need and need > 1 then t = string.format("%s %d/%d", t, have or 0, need) end
  return t
end
function QA.ObjText(ob) return objText(ob) end

-- druhý řádek „plnit“: co udělat + u koho / z čeho padá; nil = jen jméno cíle (úkol nejde spárovat)
QA.GOAL_VERB = { item = "SEBRAT", monster = "ZABÍT", object = "POUŽÍT", event = "DOJÍT" }
function QA.GoalText(e)
  local g = e.goal
  if not g then return nil end
  local verb = "|cffffffff" .. (QA.GOAL_VERB[g.kind] or "PLNIT") .. "|r "
  local who = e.target
  if who and g.text:find(who, 1, true) then who = nil end   -- „Redridge Mongrel slain 3/10“ už jméno má
  local src = who and ("  |cffaaaaaa" .. (g.kind == "item" and "padá z " or "u ") .. who .. "|r") or ""
  return verb .. g.text .. src
end

function QA.ProgressText(id)
  local objs = C_QuestLog and C_QuestLog.GetQuestObjectives and C_QuestLog.GetQuestObjectives(id)
  if type(objs) ~= "table" or #objs == 0 then return nil end
  local parts, doneN = {}, 0
  for _, ob in ipairs(objs) do
    if ob.finished then doneN = doneN + 1 else parts[#parts + 1] = objText(ob) end
  end
  if #parts == 0 then return nil end
  return table.concat(parts, ", ") .. (doneN > 0 and string.format(" |cff888888(+%d hotovo)|r", doneN) or "")
end

-- 4.12. (dungeon: „kontrolka“ místo šipky – v instanci hra polohu nedává): všechny úkoly questu, hotové
-- zeleně, nehotové bíle; k nehotovým z dat, koho zabít / z čeho padá (max 3 jména); flags[i] = úkol hotový
function QA.ObjLine(q, id)
  local objs = C_QuestLog and C_QuestLog.GetQuestObjectives and C_QuestLog.GetQuestObjectives(id)
  if type(objs) ~= "table" or #objs == 0 then return nil, nil, {} end
  local g, used = dataGoals(q or {}), { monster = 0, object = 0, item = 0 }
  local parts, flags, src, seenN, verb = {}, {}, {}, {}, nil
  for i, ob in ipairs(objs) do
    local kind, x = ob.type, nil
    if g[kind] then used[kind] = used[kind] + 1; x = g[kind][used[kind]] end
    flags[i] = ob.finished and true or false
    if ob.finished then
      parts[#parts + 1] = "|cff40ff40" .. objText(ob) .. "|r"
    else
      parts[#parts + 1] = "|cffffffff" .. objText(ob) .. "|r"
      if x then
        verb = verb or (kind == "item" and "padá z" or (kind == "monster" and "zabij" or "u"))
        for _, t in ipairs(x.t) do
          if t.name and not seenN[t.name] and #src < 3 then seenN[t.name] = true; src[#src + 1] = t.name end
        end
      end
    end
  end
  return table.concat(parts, " · "), (#src > 0 and (verb .. ": " .. table.concat(src, ", ")) or nil), flags
end

-- zvuk v dungeonu (4.12.): úkol hotový = krátké pípnutí, celý quest hotový = zvuk hotového questu.
-- DB.dungSound = false vypne (/qa zvuk)
function QA.Ding(whole)
  if DB and DB.dungSound == false or not PlaySound then return end
  local S = SOUNDKIT or {}
  pcall(PlaySound, whole and (S.IG_QUEST_LIST_COMPLETE or 878) or (S.MAP_PING or 3175), "Master")
end

local function nearestOf(targets, px, py, pinst)
  local best = {}
  for _, t in ipairs(targets) do
    local before = best.p
    QA.Nearest(t.pts, px, py, pinst, best)
    if best.p ~= before then best.name, best.goal = t.name, t.goal end
  end
  if not best.p then return nil end
  best.d = math.sqrt(best.d2)
  return best
end

local function dist(a, b)
  if not (a and b) then return 0 end
  local dx, dy = a[1] - b[1], a[2] - b[2]
  return math.sqrt(dx * dx + dy * dy)
end

-- ===== výpočet seznamu =====

function QA.Speed()
  local s = QA.RUN
  if IsMounted and IsMounted() then
    local cur = GetUnitSpeed and GetUnitSpeed("player") or 0
    if cur > s then DB.mountSpeed = cur end
    s = math.max(s, DB.mountSpeed or 11.2)
  end
  return s
end

-- quest log: { [questID] = { complete, failed, title } } – moderní C_QuestLog, záložně staré API (jako Questie)
function QA.QuestLog()
  local log = {}
  local C = C_QuestLog
  local modern = C and C.GetInfo and C.GetNumQuestLogEntries
  local n = (modern and C.GetNumQuestLogEntries()) or (GetNumQuestLogEntries and GetNumQuestLogEntries()) or 0
  for i = 1, n do
    local title, isHeader, id, state
    if modern then
      local info = C.GetInfo(i)
      if info then
        title, isHeader, id = info.title, info.isHeader, info.questID
        if id and not isHeader then
          if C.IsFailed and C.IsFailed(id) then state = -1 elseif C.IsComplete and C.IsComplete(id) then state = 1 end
        end
      end
    elseif GetQuestLogTitle then
      local _
      title, _, _, isHeader, _, state, _, id = GetQuestLogTitle(i)
    end
    if title and not isHeader and id and id > 0 then
      log[id] = { complete = state == 1, failed = state == -1, title = title }
    end
  end
  return log
end

-- odevzdané questy: { [id] = true }; ze hry jednou (po přihlášení / změně), QUEST_TURNED_IN doplní hned
local done
function QA.Done(refresh)
  if done and not refresh then return done end
  local t = {}
  if C_QuestLog and C_QuestLog.GetAllCompletedQuestIDs then
    for _, id in ipairs(C_QuestLog.GetAllCompletedQuestIDs() or {}) do t[id] = true end
  elseif GetQuestsCompleted then
    for id, v in pairs(GetQuestsCompleted() or {}) do if v then t[id] = true end end
  end
  done = t
  return done
end
function QA.MarkDone(id) if id then QA.Done()[id] = true end end

-- bitové AND bez knihovny bit (masky ras / povolání)
local function band(a, b)
  if bit and bit.band then return bit.band(a, b) end
  local r, p = 0, 1
  while a > 0 and b > 0 do
    if a % 2 == 1 and b % 2 == 1 then r = r + p end
    a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
  end
  return r
end

-- profese: skill podle ID řádku (164 Blacksmithing, 165 Leatherworking, 171 Alchemy, 185 Cooking, …)
local SKILL_NAME = { [164] = "Blacksmithing", [165] = "Leatherworking", [171] = "Alchemy", [182] = "Herbalism",
  [185] = "Cooking", [186] = "Mining", [197] = "Tailoring", [202] = "Engineering", [333] = "Enchanting",
  [356] = "Fishing", [393] = "Skinning", [129] = "First Aid" }
function QA.SkillRank(skillId)
  if GetProfessions and GetProfessionInfo then
    for _, i in ipairs({ GetProfessions() }) do
      if i then
        local _, _, rank, _, _, _, line = GetProfessionInfo(i)
        if line == skillId then return rank or 0 end
      end
    end
  end
  if GetNumSkillLines and GetSkillLineInfo and SKILL_NAME[skillId] then
    for i = 1, GetNumSkillLines() do
      local name, header, _, rank = GetSkillLineInfo(i)
      if not header and name == SKILL_NAME[skillId] then return rank or 0 end
    end
  end
  return nil
end

local function repOK(min, max)
  if not GetFactionInfoByID then return not min end
  for _, r in ipairs({ min or false, max or false }) do
    if r then
      local name, _, _, _, _, val = GetFactionInfoByID(r[1])
      if r == min and not (name and (val or 0) >= r[2]) then return false end
      if r == max and name and (val or 0) >= r[2] then return false end
    end
  end
  return true
end

local function spellKnown(id)
  return (IsPlayerSpell and IsPlayerSpell(id)) or (IsSpellKnown and IsSpellKnown(id)) or false
end

-- jde quest vzít? stejná pravidla jako Questie (QuestieDB.IsDoable): rasa, povolání, level, předchozí questy,
-- vylučující questy, řetězy, profese, reputace, kouzla. c = { done, log, level, race, class }
function QA.Doable(id, q, c)
  local d, log = c.done, c.log
  local function active(x) return x and x ~= 0 and (d[x] or log[x]) end
  if d[id] or log[id] or q.ev then return false end
  if q.ra and q.ra ~= 0 and c.race and band(q.ra, c.race) == 0 then return false end
  if q.cl and q.cl ~= 0 and c.class and band(q.cl, c.class) == 0 then return false end
  if (q.rl or q.lv or 0) > c.level then return false end
  if q.ml and c.level > q.ml then return false end
  if q.p1 then
    local ok = false
    for _, x in ipairs(q.p1) do if d[x] then ok = true; break end end
    if not ok then return false end
  elseif q.pg then
    -- všechny předchozí; místo nesplněného stačí splněný quest s ním vylučující (záporné ID = bez výjimky)
    local D = QA.Data()
    for _, x in ipairs(q.pg) do
      if x < 0 then
        if not d[-x] then return false end
      elseif not d[x] then
        local alt = false
        for _, y in ipairs((D.q[x] and D.q[x].ex) or {}) do if d[y] then alt = true end end
        if not alt then return false end
      end
    end
  end
  if q.pa and not log[q.pa] then return false end
  if active(q.nx) or active(q.bf) then return false end
  for _, x in ipairs(q.ex or {}) do if d[x] or log[x] then return false end end
  for _, x in ipairs(q.bc or {}) do if log[x] then return false end end
  if q.dis and log[q.dis] then return false end
  if q.au and d[q.au] then return false end
  if q.as and not (d[q.as] or log[q.as]) then return false end
  if q.sk and (QA.SkillRank(q.sk[1]) or -1) < (q.sk[2] or 0) then return false end
  if (q.rmin or q.rmax) and not repOK(q.rmin, q.rmax) then return false end
  if q.rk or (q.spc and q.spc > 0) then return false end   -- hodnost / specializace profese: vzácné, radši ne
  if q.spl and q.spl ~= 0 then
    local k = spellKnown(math.abs(q.spl))
    if (q.spl > 0) ~= k then return false end
  end
  return true
end

-- značka questu: oprava z dat (Questie), jinak ze hry; 1 elite, 41 PvP, 62/88/89 raid, 81 dungeon
local GROUP_TAG = { [1] = true, [41] = true, [62] = true, [81] = true, [88] = true, [89] = true }
local function questTag(id, q)
  if q.tag then return q.tag end
  if C_QuestLog and C_QuestLog.GetQuestTagInfo then
    local ok, info = pcall(C_QuestLog.GetQuestTagInfo, id)
    return ok and type(info) == "table" and info.tagID or nil
  end
end

local function skipQuest(id, q)
  if DB and DB.group then return false end
  return GROUP_TAG[questTag(id, q) or 0] or false
end

-- šedý quest (jako Questie.IsTrivial): víc než „zelený rozsah“ pod levelem hráče
function QA.IsTrivial(level, plvl)
  if not level or level < 0 then return false end
  local green
  if C_QuestLog and C_QuestLog.GetTrivialRange then green = C_QuestLog.GetTrivialRange()
  elseif GetQuestGreenRange then green = GetQuestGreenRange() end
  if not tonumber(green) then
    green = plvl <= 5 and 5 or plvl <= 39 and (math.floor(plvl / 10) + 5) or plvl <= 59 and (math.floor(plvl / 5) + 1) or 9
  end
  return level - plvl < -2 and -(level - plvl) > green
end

-- XP za quest (jako Questie QuestXP): základ z dat podle levelu questu, upravený podle levelu hráče
function QA.QuestXP(id)
  local D = QA.Data()
  local e = D and D.xp and D.xp[id]
  if not e then return 0 end
  local lvl, xp = e[1], e[2]
  local plvl = UnitLevel and UnitLevel("player") or 0
  if GetMaxPlayerLevel and plvl >= GetMaxPlayerLevel() then return 0 end
  local m = math.max(1, math.min(10, 2 * (lvl - plvl) + 20))
  xp = xp * m / 10
  if xp <= 100 then xp = 5 * math.floor((xp + 2) / 5)
  elseif xp <= 500 then xp = 10 * math.floor((xp + 5) / 10)
  elseif xp <= 1000 then xp = 25 * math.floor((xp + 12) / 25)
  else xp = 50 * math.floor((xp + 25) / 50) end
  return math.floor(xp)
end
local questXP = QA.QuestXP

-- seznam questů, které jde vzít (QA.Doable přes všechna data) – přepočet jen po změně (quest log, level,
-- odevzdání, profese); mezi tím se počítají jen vzdálenosti
local avail, availLvl
-- hráč pro QA.Doable: odevzdané, quest log, level, maska rasy a povolání
function QA.Me(log)
  -- (ne „UnitRace and UnitRace()“ – „and“ by nechal jen první návratovou hodnotu)
  local race, cls
  if UnitRace then race = select(3, UnitRace("player")) end
  if UnitClass then cls = select(3, UnitClass("player")) end
  return { done = QA.Done(), log = log or QA.QuestLog(), level = UnitLevel and UnitLevel("player") or 0,
           race = race and 2 ^ (race - 1), class = cls and 2 ^ (cls - 1) }
end

function QA.Available(log)
  local plvl = UnitLevel and UnitLevel("player") or 0
  if avail and availLvl == plvl then return avail end
  availLvl = plvl
  local D = QA.Data()
  local c = QA.Me(log)
  avail = {}
  for id, q in pairs(D.q) do
    if QA.Doable(id, q, c) then avail[#avail + 1] = id end
  end
  table.sort(avail)
  return avail
end
function QA.AvailDirty() avail = nil; QA.zfit = {} end

-- ===== dungeon: questy připravit předem (3.12.) =====
-- Vybereš dungeon (tlačítko Dungeon) -> seznam ukáže jen to, co je potřeba udělat, než tam půjdeš: questy
-- do dungeonu vzít, a když to ještě nejde, nejbližší kroky jejich řetězu (předquesty k vzetí / splnění /
-- odevzdání). Quest v logu = „připraveno“, splníš ho v dungeonu. Questy do dungeonu = zoneOrSort v datech
-- (QAData.dung z QuestieDB: zóna dungeonu + alternativní zóny).

-- questy patřící k dungeonu (pro rasu a povolání hráče, bez svátků); seznam ID se drží v paměti
local dungQ = {}
function QA.DungeonQuests(did)
  if dungQ[did] then return dungQ[did] end
  local D = QA.Data()
  local dg = D and D.dung and D.dung[did]
  if not dg then return {} end
  local c = QA.Me({})
  local function forMe(q)
    return q and not q.ev
      and not (q.ra and q.ra ~= 0 and c.race and band(q.ra, c.race) == 0)
      and not (q.cl and q.cl ~= 0 and c.class and band(q.cl, c.class) == 0)
  end
  local out = {}
  if dg.q then
    -- seznam z OneForAll (dg.qs = frakce questu, když není pro obě)
    for _, id in ipairs(dg.q) do
      local side = dg.qs and dg.qs[id]
      if forMe(D.q[id]) and not (side and side ~= D.letter) then out[#out + 1] = id end
    end
  else
    local zones = { [did] = true }
    for _, a in ipairs(dg.a or {}) do zones[a] = true end
    for id, q in pairs(D.q) do
      if zones[q.zs or 0] and forMe(q) then out[#out + 1] = id end
    end
  end
  table.sort(out)
  dungQ[did] = out
  return out
end

-- rozsah levelů questů dungeonu (nejnižší „od levelu“, nejvyšší level questu)
function QA.DungeonLevels(did)
  local D, lo, hi = QA.Data(), nil, nil
  local dg = D.dung and D.dung[did]
  if dg and dg.lo then return dg.lo, dg.hi or dg.lo end   -- doporučený rozsah (OneForAll)
  for _, id in ipairs(QA.DungeonQuests(did)) do
    local q = D.q[id]
    local l = q.lv or q.rl or 0
    if l > 0 then lo, hi = math.min(lo or l, l), math.max(hi or l, l) end
  end
  return lo or 0, hi or 0
end

-- nejbližší kroky řetězu ke questu id, který ještě nejde vzít: předquesty v logu nebo k vzetí (out = {id = true});
-- vrátí nejnižší level, od kterého by řetěz šel dál, když teď nic udělat nejde
function QA.ChainSteps(id, c, out, seen, depth)
  local D = QA.Data()
  local q = D.q[id]
  seen[id] = true
  if not q or depth > 25 then return nil end
  local pre = {}
  if q.p1 then
    -- stačí jeden z nich (žádný hotový): ten, který je v logu / jde vzít, jinak první
    local anyDone, pick = false, nil
    for _, x in ipairs(q.p1) do
      if c.done[x] then anyDone = true end
      if not pick and (c.log[x] or (D.q[x] and QA.Doable(x, D.q[x], c))) then pick = x end
    end
    if not anyDone then pre = { pick or q.p1[1] } end
  elseif q.pg then
    for _, x in ipairs(q.pg) do
      local y = math.abs(x)
      if not c.done[y] then
        local alt = false
        if x > 0 then for _, z in ipairs((D.q[y] and D.q[y].ex) or {}) do if c.done[z] then alt = true end end end
        if not alt then pre[#pre + 1] = y end
      end
    end
  end
  local wait
  for _, x in ipairs(pre) do
    local qx = D.q[x]
    if qx and not c.done[x] and not seen[x] then
      if c.log[x] or QA.Doable(x, qx, c) then
        out[x] = true
      else
        local w = QA.ChainSteps(x, c, out, seen, depth + 1)
        local lvl = qx.rl or qx.lv or 0
        if not w and lvl > c.level then w = lvl end
        if w then wait = math.min(wait or w, w) end
      end
    end
  end
  return wait
end

-- dungeony pro výběr: s questy pro tebe, v rozumném rozsahu levelů (ne všechny šedé, ne o 12+ výš), podle levelu
-- all = všechny (jinak doporučený rozsah kolem tvého levelu: ne přerostlé, nejvýš o 10 levelů výš)
function QA.DungeonList(all)
  local D = QA.Data()
  if not (D and D.dung) then return {} end
  local plvl = UnitLevel and UnitLevel("player") or 0
  local done = QA.Done()
  local out = {}
  for did, dg in pairs(D.dung) do
    local qs = QA.DungeonQuests(did)
    local lo, hi = QA.DungeonLevels(did)
    if #qs > 0 and (all or did == (DB and DB.dungeon) or (hi >= plvl - 2 and lo <= plvl + 10)) then
      local left = 0
      for _, id in ipairs(qs) do if not done[id] then left = left + 1 end end
      out[#out + 1] = { id = did, name = dg.n, lo = lo, hi = hi, n = #qs, left = left }
    end
  end
  table.sort(out, function(a, b) if a.lo ~= b.lo then return a.lo < b.lo end return a.name < b.name end)
  return out
end

function QuestAdvisor_SetDungeon(did)
  DB.dungeon = did
  if did then DB.zone = nil end   -- režim zóny a dungeonu se vylučují
  state.sel, state.scroll, state.dirty, state.dprog = 0, 0, true, nil
  state.list = {}
  if DB.collapsed then DB.collapsed = nil end
  QA.Layout()
  QA.Draw()
end

-- řádek nabídky (4.12.): „[18-23] Deadmines  3/7 hotovo · můžeš jít“
--   stav: hotovo (všechny questy) / můžeš jít (level v rozsahu) / za N lvl / přerostlý (o 3+ nad rozsahem)
function QA.DungeonLabel(d, cur)
  local plvl = UnitLevel and UnitLevel("player") or 0
  local range = d.hi > d.lo and (d.lo .. "-" .. d.hi) or tostring(d.lo)
  local st
  if d.left == 0 then st = "|cff40ff40hotovo|r"
  elseif plvl < d.lo then st = string.format("|cffff9933za %d lvl|r", d.lo - plvl)
  elseif plvl > d.hi + 2 then st = "|cff999999přerostlý|r"
  else st = "|cff40ff40můžeš jít|r" end
  local done = d.n - d.left
  return string.format("%s[%s] %s%s  |cffaaaaaa%d/%d hotovo|r · %s", cur and "|cffffd200> " or "", range, d.name,
    cur and "|r" or "", done, d.n, st)
end

-- tlačítko Dungeon: nabídka dungeonů (level questů, kolik zbývá), u vybraného „Konec“
function QA.DungeonMenuItems(all)
  local items = { { text = tx("Příprava na dungeon"), isTitle = true, notCheckable = true } }
  local function add(text, func) items[#items + 1] = { text = tx(text), notCheckable = true, func = func } end
  if DB.dungeon then add("|cffff9933Konec: zpátky na běžné questy|r", function() QuestAdvisor_SetDungeon(nil) end) end
  local shown = QA.DungeonList(all)
  for _, d in ipairs(shown) do
    add(QA.DungeonLabel(d, d.id == DB.dungeon), function() QuestAdvisor_SetDungeon(d.id) end)
  end
  if #shown == 0 then add("|cff999999žádný dungeon pro tvůj level|r", function() end) end
  if not all then
    local n = #QA.DungeonList(true)
    if n > #shown then add("Ukázat všechny dungeony (" .. n .. ")", function() QuestAdvisor_DungeonMenu(true) end) end
  end
  add("Zavřít", function() end)
  return items
end

function QuestAdvisor_DungeonMenu(all)
  if not QA.Ready() then return end
  -- 4.12.: `ui` je local až níž v souboru -> tady byl globál nil a tlačítko Dungeon spadlo (chyba na Decku)
  QA.ShowMenu(QA.DungeonMenuItems(all), QA.ui and QA.ui.dungBtn)
end

-- řazení „Nejlepší“ (3.12., místo XP/min – odhad času na zabití/drop byl moc hrubý): „jakoby vzdálenost“,
-- menší = výš. Celá zbývající cesta (e.route: u VZÍT i k cíli a k odevzdání), ale:
--   * hotový quest (odevzdat) se počítá na poloviční vzdálenost – XP je hned po příchodu,
--   * víc XP smí být dál: quest se 4× víc XP než obvykle (medián seznamu) jako by byl 2× blíž,
--     s 1/4 XP 2× dál (odmocnina, ať XP nepřebije vzdálenost úplně),
--   * do 20 yd je všechno „tady“ (rozhodne XP).
function QA.SortMode()
  return DB.sort == "near" and "near" or "best"   -- staré „xp“ z dřívějška = best
end

function QA.MedianXP(list)
  local xs = {}
  for _, e in ipairs(list) do if (e.xp or 0) > 0 then xs[#xs + 1] = e.xp end end
  if #xs == 0 then return 1 end
  table.sort(xs)
  return xs[math.floor((#xs + 1) / 2)]
end

function QA.BestKey(e, ref)
  local d = math.max(e.route or e.d or 0, 20)
  if e.kind == "turnin" then d = d * 0.5 end
  local x = math.max(e.xp or 0, ref * 0.25)
  return d / math.sqrt(x / ref)
end

-- jeden řádek: kind = "take" (vzít) / "do" (plnit) / "turnin" (odevzdat), p = kam jít teď (bod),
-- d = vzdálenost tam, sec = odhad času na celý zbytek questu, xp, rate = XP za minutu
-- ===== zóna: kam jít expit (4.12.) =====
-- Tlačítko Zóna: zóny seřazené podle XP z questů, které tam teď můžeš udělat (v logu + k vzetí, bez šedých a
-- červených); vybraná zóna = režim zóny: seznam jen s questy z ní (QA.FitsZone níž), jako Dungeon.
function QA.ZoneName(a)
  local D = QA.Data()
  local m = D and D.area and D.area[a]
  local info = m and C_Map and C_Map.GetMapInfo and C_Map.GetMapInfo(m)
  return (info and info.name) or ("zóna " .. tostring(a))
end

-- Zóna questu (4.12.): quest patří do zóny, kde se PLNÍ a ODEVZDÁVÁ – každý úkol jde udělat v ní a odevzdává se
-- v ní (k vzetí: i zadavatel v ní). Vezmeš ho v Redridge a pošle tě do Duskwoodu = v Redridge ho nechceš.
-- Výjimka: jen „zajdi za někým“ (bez úkolů) a další quest řetězu se plní zase v té zóně = odbočka tam a zpátky.
-- Úkol / NPC bez známých míst se nepočítá; chybí-li místa úplně, rozhoduje zóna zadání v datech (q.zs).
local function inMap(targets, map)
  local any = false
  for _, t in ipairs(targets) do
    for _, p in ipairs(t.pts or {}) do
      any = true
      if p[4] == map then return true, true end
    end
  end
  return false, any
end

QA.zfit = {}   -- cache FitsZone a navazujících questů (vyprázdní QA.AvailDirty)
-- navazující questy (mají id mezi předquesty p1 / pg)
local function followUps(id)
  local nextOf = QA.zfit.next
  if not nextOf then
    nextOf = {}
    QA.zfit.next = nextOf
    for qid, q in pairs(QA.Data().q) do
      for _, list in ipairs({ q.p1 or {}, q.pg or {} }) do
        for _, x in ipairs(list) do
          local k = math.abs(x)
          nextOf[k] = nextOf[k] or {}
          table.insert(nextOf[k], qid)
        end
      end
    end
  end
  return nextOf[id] or {}
end

function QA.FitsZone(id, q, a, giver, depth)
  local D = QA.Data()
  local map = D and D.area and D.area[a]
  if not (map and q) then return false end
  depth = depth or 0
  local key = id .. ":" .. map .. (giver and "g" or "") .. depth
  local zfit = QA.zfit
  if zfit[key] ~= nil then return zfit[key] end
  zfit[key] = false   -- proti zacyklení řetězu
  local ok, tasks = true, 0
  local function need(targets)
    local yes, any = inMap(targets, map)
    if any then
      tasks = tasks + 1
      if not yes then ok = false end
    end
  end
  if giver then
    local yes, any = inMap(QA.StarterTargets(q), map)
    if (any and not yes) or (not any and q.zs and D.area[q.zs] ~= map) then ok = false end
  end
  if ok then
    local g = dataGoals(q)
    for _, kind in ipairs({ "monster", "object", "item" }) do
      for _, x in ipairs(g[kind]) do need(x.t) end
    end
    local te = {}
    if trigger(q, id, te) then need(te) end
  end
  if ok then
    local yes, any = inMap(QA.FinisherTargets(q), map)
    if not any then
      ok = tasks > 0 or (q.zs ~= nil and D.area[q.zs] == map)
    elseif not yes then
      ok = false
      if tasks == 0 and depth < 3 then
        for _, nid in ipairs(followUps(id)) do
          if D.q[nid] and QA.FitsZone(nid, D.q[nid], a, false, depth + 1) then ok = true; break end
        end
      end
    end
  end
  zfit[key] = ok
  return ok
end

-- zóna, do které quest patří (kandidáti: zóna zadání, místa zadavatele a odevzdání); nil = vede jinam
function QA.QuestZone(id, q, giver)
  local D = QA.Data()
  local zrev = QA.zfit.rev
  if not zrev then
    zrev = {}
    QA.zfit.rev = zrev
    for a, m in pairs(D.area) do if not zrev[m] or a < zrev[m] then zrev[m] = a end end
  end
  local seen = {}
  local function try(m)
    local a = m and zrev[m]
    if not a or seen[m] then return end
    seen[m] = true
    if QA.FitsZone(id, q, a, giver) then return a end
  end
  local r = try(q.zs and D.area[q.zs])
  if r then return r end
  for _, list in ipairs({ QA.FinisherTargets(q), QA.StarterTargets(q) }) do
    for _, t in ipairs(list) do
      for _, p in ipairs(t.pts or {}) do
        r = try(p[4])
        if r then return r end
      end
    end
  end
end

function QA.ZoneList()
  local D = QA.Data()
  if not (D and D.area) then return {} end
  local plvl = UnitLevel and UnitLevel("player") or 0
  local log, done = QA.QuestLog(), QA.Done()
  local z = {}
  local function addQ(id, q, inLog)
    if DB and DB.hidden and DB.hidden[id] then return end
    local a = QA.QuestZone(id, q, not inLog)
    if not a then return end
    local e = z[a] or { id = a, n = 0, xp = 0, log = 0 }
    z[a] = e
    e.n, e.xp = e.n + 1, e.xp + questXP(id)
    if inLog then e.log = e.log + 1 end
    local l = q.lv or 0
    if l > 0 then e.lo, e.hi = math.min(e.lo or l, l), math.max(e.hi or l, l) end
  end
  for id, l in pairs(log) do
    local q = D.q[id]
    if q and not l.failed and not done[id] then addQ(id, q, true) end
  end
  for _, id in ipairs(QA.Available(log)) do
    local q = D.q[id]
    if not log[id] and not (plvl > 0 and (q.lv or 0) >= plvl + 5) and not skipQuest(id, q)
        and not QA.IsTrivial(q.lv, plvl) then
      addQ(id, q)
    end
  end
  local _, _, pinst = QA.PlayerPos()
  local myMap = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
  local out = {}
  for a, e in pairs(z) do
    e.name = QA.ZoneName(a)
    e.here = myMap ~= nil and D.area[a] == myMap
    local _, _, inst = QA.WorldPos(D.area[a], 0.5, 0.5)
    e.far = pinst ~= nil and inst ~= nil and inst ~= pinst   -- jiný kontinent
    out[#out + 1] = e
  end
  table.sort(out, function(x, y) if x.xp ~= y.xp then return x.xp > y.xp end return x.id < y.id end)
  return out
end

function QuestAdvisor_SetZone(a)
  DB.zone = a
  if a then DB.dungeon = nil end
  state.sel, state.scroll, state.dirty = 0, 0, true
  state.list = {}
  if DB.collapsed then DB.collapsed = nil end
  QA.Layout()
  QA.Draw()
end

-- nabídka: nejlepší zóny (XP), u vybrané „Konec“; „tady“ = zóna, kde stojíš
function QA.ZoneMenuItems()
  local plvl = UnitLevel and UnitLevel("player") or 0
  local items = { { text = tx("Kam jít expit (lvl " .. plvl .. ")"), isTitle = true, notCheckable = true } }
  local function add(t, func) items[#items + 1] = { text = tx(t), notCheckable = true, func = func } end
  if DB.zone then add("|cffff9933Konec: všechny questy|r", function() QuestAdvisor_SetZone(nil) end) end
  local list = QA.ZoneList()
  for i, e in ipairs(list) do
    if i > 8 then break end
    local range = (e.lo and e.hi and e.hi > e.lo) and (e.lo .. "-" .. e.hi) or tostring(e.lo or "?")
    add(string.format("%s%s|r  |cffaaaaaa%d questů · %s XP · lvl %s|r%s%s",
      e.id == DB.zone and "|cffffd200> " or "", e.name, e.n, e.xp >= 1000 and string.format("%.1fk", e.xp / 1000) or e.xp,
      range, e.here and "  |cff40ff40tady|r" or "", e.far and "  |cff999999jiný kontinent|r" or ""),
      function() QuestAdvisor_SetZone(e.id) end)
  end
  if #list == 0 then add("|cff999999žádná zóna s questy pro tvůj level|r", function() end) end
  add("Zavřít", function() end)
  return items
end

function QuestAdvisor_ZoneMenu()
  if not QA.Ready() then return end
  QA.ShowMenu(QA.ZoneMenuItems(), QA.ui and QA.ui.zoneBtn)
end

function QA.Compute()
  local D = QA.Data()
  if not D then state.list, state.why = {}, "chybí data questů (Quest\\QData.lua)"; return state.list end
  local px, py, pinst = QA.PlayerPos()
  -- v dungeonu (instance) poloha není -> seznam dungeonu jde i tak (bez vzdáleností)
  if not px and not (DB.dungeon and D.dung and D.dung[DB.dungeon]) then
    state.list, state.why = {}, "neznámá poloha (instance?)"; return state.list
  end
  local speed = QA.Speed()
  local list = {}
  local log = QA.QuestLog()
  state.givers = {}

  -- route = celá zbývající cesta (yd): odevzdat = k NPC, plnit = k cíli + k odevzdání,
  -- vzít = k zadavateli + k cíli + k odevzdání (3.12.: řadilo se jen podle zadavatele, a pak „Bůh ví kam“)
  local function add(id, q, kind, step, sec, route)
    local xp = questXP(id)
    sec = math.max(30, sec)
    list[#list + 1] = {
      id = id, name = q.n or ("quest " .. id), level = q.lv or 0, kind = kind,
      p = step.p, d = step.d, target = step.name, goal = kind == "do" and step.goal or nil,
      sec = sec, xp = xp, rate = xp * 60 / sec,
      route = route or step.d,
    }
  end
  local plvl = UnitLevel and UnitLevel("player") or 0

  if DB.dungeon and D.dung and D.dung[DB.dungeon] then
    return QA.ComputeDungeon(DB.dungeon, list, add, log, px, py, pinst, speed)
  end

  -- questy v logu (odevzdaný může v logu chvíli zůstat, než ho hra odebere -> ne)
  local doneQ = QA.Done()
  -- režim zóny (4.12.): jen questy, které se v té zóně plní a odevzdávají (QA.FitsZone); vzít se počítá
  -- u víc zadavatelů (celá zóna)
  local zone = DB.zone
  local function inZone(id, q, giver) return not zone or QA.FitsZone(id, q, zone, giver) end
  for id, l in pairs(log) do
    local q = D.q[id]
    if q and inZone(id, q) and not l.failed and not doneQ[id] and not (DB.hidden and DB.hidden[id]) then
      local fin = QA.FinisherTargets(q)
      if l.complete then
        local f = nearestOf(fin, px, py, pinst)
        if f then add(id, q, "turnin", f, f.d / speed + QA.T_TALK) end
      else
        local targets, cost = QA.LogObjectives(q, id)
        local o = nearestOf(targets, px, py, pinst)
        if o then
          local f = nearestOf(fin, o.p[1], o.p[2], pinst)
          add(id, q, "do", o, (o.d + (f and f.d or 0)) / speed + cost + QA.T_TALK, o.d + (f and f.d or 0))
        end
      end
    end
  end

  -- questy, které můžeš vzít (to, co Questie ukazuje na mapě jako „!“) – po celém světě -> napřed jen
  -- vzdálenost k zadavateli, úkoly (dražší) se počítají jen u QA.TAKE_MAX nejbližších
  local givers = {}
  for _, id in ipairs(QA.Available(log)) do
    if not log[id] and not (DB.hidden and DB.hidden[id]) then
      local q = D.q[id]
      -- červené (o 5+ levelů výš) nebrat: na tvém levelu to nedáš (3.12.: radilo [60] na levelu 22)
      local red = plvl > 0 and (q.lv or 0) >= plvl + 5
      if not red and not skipQuest(id, q) and not QA.IsTrivial(q.lv, plvl) then
        -- „!“ na mapě: všechny zóny, i v režimu zóny (4.12.: v Duskwoodu nic, když byl zapnutý režim Redridge)
        state.givers[#state.givers + 1] = { id = id, q = q }
        if inZone(id, q, true) then
          local g = nearestOf(QA.StarterTargets(q), px, py, pinst)
          if g then givers[#givers + 1] = { id = id, q = q, g = g } end
        end
      end
    end
  end
  table.sort(givers, function(a, b) if a.g.d ~= b.g.d then return a.g.d < b.g.d end return a.id < b.id end)
  for i = 1, math.min(#givers, zone and math.max(QA.TAKE_MAX, 40) or QA.TAKE_MAX) do
    local id, q, g = givers[i].id, givers[i].q, givers[i].g
    local targets, cost = QA.RawObjectives(q, id)
    local o = nearestOf(targets, g.p[1], g.p[2], pinst)
    local f = nearestOf(QA.FinisherTargets(q), (o or g).p[1], (o or g).p[2], pinst)
    local walk = g.d + (o and o.d or 0) + (f and f.d or 0)
    add(id, q, "take", g, walk / speed + cost + 2 * QA.T_TALK, walk)
  end

  local sort = QA.SortMode()
  if sort == "best" then
    local ref = QA.MedianXP(list)
    for _, e in ipairs(list) do e.score = QA.BestKey(e, ref) end
  end
  table.sort(list, function(a, b)
    if sort == "near" then
      if a.d ~= b.d then return a.d < b.d end
    elseif a.score ~= b.score then
      return a.score < b.score
    end
    return a.id < b.id
  end)
  state.list, state.why = list, (#list == 0) and (zone and "v téhle zóně teď nic – Konec = všechny questy"
    or "žádný quest poblíž") or nil
  return list
end

-- seznam pro dungeon: nejdřív co udělat teď (předquesty, vzít, odevzdat) podle vzdálenosti, pak „připraveno“
-- (quest do dungeonu v logu), nakonec „později“ (chce vyšší level). e.forq = pro který quest do dungeonu.
-- state.dprog = { ready = v logu, total = zbývá udělat, done = hotovo }
function QA.ComputeDungeon(did, list, add, log, px, py, pinst, speed)
  local D = QA.Data()
  local dg = D.dung[did]
  local c = QA.Me(log)
  local seen, prog = {}, { ready = 0, total = 0, done = 0 }
  local function hidden(id) return DB.hidden and DB.hidden[id] end
  local function entrance()
    local best = px and nearestOf({ { pts = QA.Points("d" .. did, dg.e), name = dg.n } }, px, py, pinst)
    return best or { name = dg.n }
  end
  -- jeden quest: v logu -> plnit / odevzdat, jinak vzít (u zadavatele); bez polohy jen řádek bez šipky
  local function step(id, forq, group)
    if seen[id] or hidden(id) then return end
    seen[id] = true
    local q = D.q[id]
    local l = log[id]
    local n0 = #list
    if not px then
      -- v instanci (bez polohy): hotový quest = komu odevzdat (jméno z dat), odsune se pod rozdělané
      local name = l and dg.n or "mimo dungeon"
      if l and l.complete then
        local f = QA.FinisherTargets(q)[1]
        name = f and f.name or "?"
      end
      add(id, q, l and (l.complete and "turnin" or "ready") or "take", { name = name }, 0)
      if l and l.complete and #list > n0 then list[#list].late = true end
    elseif l and l.complete then
      local f = nearestOf(QA.FinisherTargets(q), px, py, pinst)
      add(id, q, "turnin", f or { name = "?" }, f and (f.d / speed + QA.T_TALK) or 0)
    elseif l then
      local targets, cost = QA.LogObjectives(q, id)
      local o = nearestOf(targets, px, py, pinst)
      local f = o and nearestOf(QA.FinisherTargets(q), o.p[1], o.p[2], pinst)
      add(id, q, "do", o or { name = "?" }, o and ((o.d + (f and f.d or 0)) / speed + cost) or 0,
          o and (o.d + (f and f.d or 0)) or nil)
    else
      local g = nearestOf(QA.StarterTargets(q), px, py, pinst)
      add(id, q, "take", g or { name = "?" }, g and (g.d / speed + QA.T_TALK) or 0)
    end
    local e = list[#list]
    if #list > n0 then e.forq, e.group = forq, e.late and 2.5 or group end
  end
  -- zvuk při dokončení (QA.Ding): porovnat úkoly s minulým výpočtem; poprvé jen zapamatovat
  state.objSeen = state.objSeen or {}
  local function watch(id, flags, complete)
    local old = state.objSeen[id]
    state.objSeen[id] = { flags = flags, complete = complete }
    if not old then return end
    if complete and not old.complete then QA.Ding(true) return end
    for i, f in ipairs(flags) do
      if f and old.flags[i] == false then QA.Ding(false) return end
    end
  end
  for _, id in ipairs(QA.DungeonQuests(did)) do
    if c.done[id] then
      prog.done = prog.done + 1
    elseif not hidden(id) then
      prog.total = prog.total + 1
      local q, l = D.q[id], log[id]
      local objLine, objSrc, flags
      if l then
        objLine, objSrc, flags = QA.ObjLine(q, id)
        watch(id, flags, l.complete and true or false)
      end
      if l and not l.complete and not l.failed then
        -- připraveno: splníš v dungeonu; šipka ke vchodu – nebo k místu úkolu, když je blíž
        -- (4.12.: např. Deviate Hides – raptoři jsou i v jeskyni před vchodem); v řádku postup úkolů
        prog.ready = prog.ready + 1
        seen[id] = true
        local en = entrance()
        local o = px and nearestOf((QA.LogObjectives(q, id)), px, py, pinst)
        local tgt = (o and (not en.d or o.d < en.d)) and o or en
        add(id, q, "ready", tgt, 0, tgt.d)
        local e = list[#list]
        e.group, e.prog, e.atObj = 2, objLine, tgt ~= en
        e.src, e.inside = objSrc, not px
      elseif l or QA.Doable(id, q, c) then
        step(id, nil, 1)
      else
        local steps, seenC = {}, {}
        local wait = QA.ChainSteps(id, c, steps, seenC, 0)
        -- řetěz z OneForAll (D.ch, povinné kroky v pořadí): první nehotový krok, když data QuestieDB nic nedala
        if not next(steps) and D.ch and D.ch[id] then
          for _, x in ipairs(D.ch[id]) do
            local qx = D.q[x]
            if qx and not c.done[x] then
              if log[x] or QA.Doable(x, qx, c) then steps[x] = true
              else
                local w = QA.ChainSteps(x, c, steps, seenC, 1)
                local lvl = qx.rl or qx.lv or 0
                if not w and not next(steps) and lvl > c.level then w = lvl end
                if w then wait = math.min(wait or w, w) end
              end
              break
            end
          end
        end
        local ids = {}
        for x in pairs(steps) do ids[#ids + 1] = x end
        table.sort(ids)
        for _, x in ipairs(ids) do step(x, q.n or ("quest " .. id), 1) end
        if #ids == 0 then
          -- teď nic: chce vyšší level (nebo podmínku, kterou neumíme poznat)
          local lvl = wait or ((q.rl or q.lv or 0) > c.level and (q.rl or q.lv)) or nil
          seen[id] = true
          add(id, q, "wait", { name = lvl and ("od levelu " .. lvl) or "teď nejde vzít" }, 0)
          list[#list].group = 3
        end
      end
    end
  end
  table.sort(list, function(a, b)
    local ga, gb = a.group or 1, b.group or 1
    if ga ~= gb then return ga < gb end
    local da, db = a.route or a.d or 0, b.route or b.d or 0
    if da ~= db then return da < db end
    return a.id < b.id
  end)
  state.dprog = prog
  state.list = list
  state.why = (#list == 0) and (prog.total == 0 and "dungeon máš hotový" or "nic k přípravě") or nil
  return list
end

-- ===== panel =====

local frame
local rows = {}
local ui = {}
QA.ui = ui   -- pro funkce výš v souboru (QuestAdvisor_DungeonMenu)
QA.ui, QA.rows = ui, rows
-- vzhled jako tracker Questie (3.12.): bez boxu, písmo s obrysem, název v barvě obtížnosti, pod ním řádek
-- 3.12.: větší kvůli Steam Decku (malá obrazovka)
local ROW_H, W, HEAD_H, STRIP_H = 44, 420, 30, 24
local FONT = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"

local KIND = {
  take = "|cffffd200VZÍT|r u", ["do"] = "|cffffffffPLNIT|r:", turnin = "|cff40ff40ODEVZDAT|r u",
  ready = "|cff40ff40PŘIPRAVENO|r - splníš v", wait = "|cff999999POZDĚJI|r:",
}

local function text(parent, size, r, g, b)
  local f = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  f:SetFont(FONT, size, "OUTLINE")
  f:SetJustifyH("LEFT")
  f:SetWordWrap(false)
  if r then f:SetTextColor(r, g, b) end
  return f
end

-- ploché tlačítko lišty (3.12.: místo červených UIPanelButton – tmavý podklad, zlatý text a linka dole,
-- při najetí zesvětlí, vypnuté zešedne); tip = popisek při najetí
local function smallButton(label, w, onClick, tip, parent)
  local b = CreateFrame("Button", nil, parent or frame)
  b:SetSize(w, 22)
  local bg = b:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0.06, 0.06, 0.08, 0.75)
  local line = b:CreateTexture(nil, "BORDER")
  line:SetPoint("BOTTOMLEFT"); line:SetPoint("BOTTOMRIGHT"); line:SetHeight(2)
  line:SetColorTexture(1, 0.82, 0, 0.55)
  b.line = line
  local hl = b:CreateTexture(nil, "HIGHLIGHT")
  hl:SetAllPoints()
  hl:SetColorTexture(1, 0.82, 0, 0.18)
  b.label = text(b, 13, 1, 0.82, 0)
  b.label:SetPoint("LEFT", 2, 1); b.label:SetPoint("RIGHT", -2, 1)
  b.label:SetJustifyH("CENTER")
  -- text na tlačítku (_text kvůli testům, jako u UIPanelButton)
  function b:SetText(t) self._text = t; self.label:SetText(t) end
  function b:GetText() return self._text end
  b:SetText(tx(label))
  b:SetScript("OnClick", onClick)
  b:SetScript("OnEnable", function(self) self.label:SetAlpha(1); self.line:SetAlpha(1) end)
  b:SetScript("OnDisable", function(self) self.label:SetAlpha(0.35); self.line:SetAlpha(0.3) end)
  if tip then
    b:SetScript("OnEnter", function(self)
      if not GameTooltip then return end
      GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
      GameTooltip:SetText(tx(type(tip) == "function" and tip() or tip), 1, 1, 1, 1, true)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
  end
  return b
end

-- barva podle obtížnosti questu (jako v quest logu / Questie): šedá–zelená–žlutá–oranžová–červená
local function levelColor(level)
  if GetQuestDifficultyColor then
    local ok, c = pcall(GetQuestDifficultyColor, level)
    if ok and type(c) == "table" and c.r then return c.r, c.g, c.b end
  end
  return 1, 0.82, 0
end

-- vzdálenost v metrech (hra počítá v yardech; 3.12.: „yd“ a pak „km“ bylo matoucí, minimapa ukazuje metry)
local function fmtDist(d)
  if not d then return "" end
  local m = d * 0.9144
  if m >= 1000 then return string.format("%.1f km", m / 1000) end
  return string.format("%d m", m)
end

-- 4.12.: poloha vždy podle LEVÉHO HORNÍHO rohu. Hra po přetažení ukotví okno k nejbližšímu bodu
-- (CENTER, RIGHT…) a sbalení/rozbalení (změna výšky) pak hlavičkou poskočilo – horní okraj musí stát.
local function pinTop()
  if not frame then return end
  local l, t = frame:GetLeft(), frame:GetTop()
  if not (l and t) then return end
  frame:ClearAllPoints()
  frame:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", l, t)
end

local function savePos()
  if not frame then return end
  pinTop()
  local p, _, rp, x, y = frame:GetPoint()
  DB.pos = { p, rp, x, y }
end

local function build()
  if frame then return end
  frame = CreateFrame("Frame", "QuestAdvisorFrame", UIParent)
  frame:SetSize(W, HEAD_H + QA.ROWS * ROW_H + 4)
  frame:SetFrameStrata("LOW")
  -- výchozí místo: vpravo pod minimapou (kde bývá tracker questů); přetažením se přesune a zapamatuje
  local pos = DB.pos
  if pos then frame:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4]) else frame:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -30, -250) end
  -- starší uložená poloha (CENTER / RIGHT…) -> přepočítat na levý horní roh, ať sbalení neposkočí
  if pos and pos[1] ~= "TOPLEFT" then savePos() end
  frame:SetMovable(true)
  frame:SetClampedToScreen(true)
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", function(self) self:StartMoving() end)
  frame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); savePos() end)
  -- jen jemné ztmavení pod textem (čitelnost na světlé trávě), žádný černý box
  local bg = frame:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0, 0, 0, 0.18)

  ui.title = text(frame, 15, 1, 0.82, 0)
  ui.title:SetPoint("TOPLEFT", 6, -8)
  -- 3.12.: místo křížku „Skrýt“ – panel se sbalí na tenhle řádek a „Zobrazit“ ho vrátí (křížek ho
  -- schoval úplně a zpátky šel jen přes /qa)
  ui.hide = smallButton("Skrýt", 52, function() QuestAdvisor_Toggle() end, "Sbalit panel na jeden řádek")
  ui.hide:SetPoint("TOPRIGHT", -3, -4)
  ui.map = smallButton("Mapa", 48, function() QuestAdvisor_ShowOnMap() end, "Vybraný quest na mapě")
  ui.map:SetPoint("RIGHT", ui.hide, "LEFT", -3, 0)
  ui.sort = smallButton("Nejlepší", 68, function() QuestAdvisor_CycleSort() end,
    "Řazení: nejlepší (blízko + hodně XP) / jen nejbližší")
  ui.sort:SetPoint("RIGHT", ui.map, "LEFT", -3, 0)
  ui.arrowBtn = smallButton("Šipka", 52, function() QuestAdvisor_ToggleArrow() end, "Velká šipka uprostřed obrazovky")
  ui.arrowBtn:SetPoint("RIGHT", ui.sort, "LEFT", -3, 0)
  ui.dungBtn = smallButton("Dungeon", 70, function() QuestAdvisor_DungeonMenu() end,
    "Příprava na dungeon: vyber dungeon a seznam ukáže, které questy (a předquesty) udělat předem")
  ui.dungBtn:SetPoint("RIGHT", ui.arrowBtn, "LEFT", -3, 0)
  ui.zoneBtn = smallButton("Zóna", 48, function() QuestAdvisor_ZoneMenu() end,
    "Kam jít expit: zóny podle XP z questů pro tvůj level; vybraná zóna = jen její questy")
  ui.zoneBtn:SetPoint("RIGHT", ui.dungBtn, "LEFT", -3, 0)
  -- zlatá linka pod lištou
  ui.sep = frame:CreateTexture(nil, "ARTWORK")
  ui.sep:SetPoint("TOPLEFT", 0, -HEAD_H + 1); ui.sep:SetPoint("TOPRIGHT", 0, -HEAD_H + 1); ui.sep:SetHeight(1)
  ui.sep:SetColorTexture(1, 0.82, 0, 0.4)
  -- pruh režimu Dungeon: název, postup přípravy, Konec
  ui.strip = CreateFrame("Frame", nil, frame)
  ui.strip:SetPoint("TOPLEFT", 0, -HEAD_H)
  ui.strip:SetSize(W, STRIP_H)
  local sbg = ui.strip:CreateTexture(nil, "BACKGROUND")
  sbg:SetAllPoints()
  sbg:SetColorTexture(0.25, 0.12, 0.02, 0.55)
  ui.stripText = text(ui.strip, 13, 1, 0.9, 0.6)
  ui.stripText:SetPoint("LEFT", 6, 0)
  ui.stripEnd = smallButton("Konec", 56, function() QuestAdvisor_SetDungeon(nil); QuestAdvisor_SetZone(nil) end,
    "Zpátky na běžné questy", ui.strip)
  ui.stripEnd:SetPoint("RIGHT", -3, 0)
  ui.stripText:SetPoint("RIGHT", ui.stripEnd, "LEFT", -4, 0)
  ui.strip:Hide()
  ui.status = text(frame, 14, 0.7, 0.7, 0.7)
  ui.status:SetPoint("TOPLEFT", 4, -HEAD_H - 4)

  for i = 1, QA.ROWS do
    local b = CreateFrame("Button", nil, frame)
    b:SetSize(W, ROW_H - 2)
    b:SetPoint("TOPLEFT", 0, -HEAD_H - (i - 1) * ROW_H)
    b.sel = b:CreateTexture(nil, "BACKGROUND")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.12)
    b.bar = b:CreateTexture(nil, "ARTWORK")
    b.bar:SetPoint("TOPLEFT"); b.bar:SetPoint("BOTTOMLEFT"); b.bar:SetWidth(3)
    b.bar:SetColorTexture(1, 0.82, 0, 0.9)
    b.arrow = b:CreateTexture(nil, "OVERLAY")
    b.arrow:SetSize(26, 26)
    b.arrow:SetPoint("TOPLEFT", 4, 0)
    b.arrow:SetTexture("Interface\\Minimap\\MinimapArrow")
    b.dist = text(b, 14, 1, 1, 1)
    b.dist:SetPoint("TOPLEFT", 32, -4); b.dist:SetWidth(62)
    b.name = text(b, 15)
    b.name:SetPoint("TOPLEFT", 96, -3); b.name:SetWidth(W - 96 - 70)
    b.xp = text(b, 14, 0.6, 0.85, 1)
    b.xp:SetPoint("TOPRIGHT", -4, -4); b.xp:SetWidth(68); b.xp:SetJustifyH("RIGHT")
    b.info = text(b, 13, 0.85, 0.85, 0.85)
    b.info:SetPoint("TOPLEFT", 32, -23); b.info:SetWidth(W - 36 - 30)
    -- levé = vybrat, pravé = nabídka (QA.RowMenu), dvojklik = vybrat + mapa (3.12.)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    b:SetScript("OnClick", function(self, btn)
      if btn == "RightButton" then QA.RowMenu(state.scroll + self.index) else QA.Select(state.scroll + self.index) end
    end)
    -- 1. klik vybral (nebo zrušil výběr, když už byl vybraný) -> dvojklik vždy vybere a otevře mapu
    b:SetScript("OnDoubleClick", function(self, btn)
      if btn == "RightButton" then return end
      QA.Select(state.scroll + self.index, true)
      QuestAdvisor_ShowOnMap()
    end)
    -- reproduktor: český dabing (WoWF.cz) – jen u vybraného řádku, když quest má nahrávku; velký kvůli dotyku
    b.voice = CreateFrame("Button", nil, b)
    b.voice:SetSize(26, 26)
    b.voice:SetPoint("BOTTOMRIGHT", -4, 0)
    local vt = b.voice:CreateTexture(nil, "ARTWORK")
    vt:SetAllPoints()
    vt:SetTexture("Interface\\Common\\VoiceChat-Speaker")
    b.voice.tex = vt
    local row = b
    b.voice:SetScript("OnClick", function()
      local e = state.list[state.scroll + row.index]
      if e then QA.PlayVoice(e.id); QA.Draw() end
    end)
    b.voice:Hide()
    b.index = i
    rows[i] = b
  end
  state.scroll = 0

  frame:SetScript("OnUpdate", function(_, el) QA.Tick(el) end)
  ui.big = QA.BuildBig()
  frame:SetScript("OnHide", function() ui.big:Hide() end)
  -- dřív křížek panel schoval úplně (DB.shown = false) -> teď místo toho sbalený
  if DB.shown == false then DB.collapsed, DB.shown = true, nil end
  frame:Show()
  QA.Layout()
end

-- rozbalený: nadpis, tlačítka, seznam; sbalený: jen řádek „Questy lvl N [Zobrazit]“ (šipka uprostřed
-- obrazovky zůstává podle tlačítka Šipka)
function QA.Layout()
  if not frame then return end
  local c = DB.collapsed and true or false
  local dung = DB.dungeon ~= nil
  local mode = dung or DB.zone ~= nil   -- pruh nahoře: režim Dungeon nebo Zóna
  local top = HEAD_H + ((mode and not c) and STRIP_H or 0)
  pinTop()   -- změna výšky nesmí posunout hlavičku (okno ukotvené horním okrajem)
  frame:SetHeight(c and HEAD_H or (top + QA.ROWS * ROW_H + 4))
  ui.hide:SetText(tx(c and "Zobrazit" or "Skrýt"))
  ui.hide:SetWidth(c and 70 or 52)
  -- v režimu Dungeon řazení nemá smysl (pořadí: udělat teď, připraveno, později)
  for _, b in ipairs({ ui.map, ui.arrowBtn, ui.dungBtn, ui.zoneBtn }) do b:SetShown(not c) end
  ui.sort:SetShown(not c and not dung)
  ui.dungBtn:ClearAllPoints()
  ui.dungBtn:SetPoint("RIGHT", ui.arrowBtn, "LEFT", -3, 0)
  ui.arrowBtn:ClearAllPoints()
  ui.arrowBtn:SetPoint("RIGHT", dung and ui.map or ui.sort, "LEFT", -3, 0)
  ui.strip:SetShown(mode and not c)
  ui.sep:SetShown(not c)
  -- nadpis jen do místa před tlačítky (3.12.: dlouhý přetékal pod tlačítka)
  ui.title:ClearAllPoints()
  ui.title:SetPoint("TOPLEFT", 6, -8)
  ui.title:SetPoint("RIGHT", c and ui.hide or ui.zoneBtn, "LEFT", -4, 0)
  for i, b in ipairs(rows) do
    b:ClearAllPoints()
    b:SetPoint("TOPLEFT", 0, -top - (i - 1) * ROW_H)
  end
  ui.status:ClearAllPoints()
  ui.status:SetPoint("TOPLEFT", 4, -top - 4)
  if c then
    for _, b in ipairs(rows) do b:Hide() end
    ui.status:Hide()
  end
end

-- úhel šipky: směr k cíli (0 = sever, proti směru hodinek, jako GetPlayerFacing) minus kam se díváš
function QA.ArrowAngle(p)
  if not (p and GetPlayerFacing) then return nil end
  local px, py, pinst = QA.PlayerPos()
  if not px or pinst ~= p[3] then return nil end
  local ang = QA.WorldVector(px, py, p[1], p[2])
  local face = GetPlayerFacing()
  if not (ang and face) then return nil end
  return ang - face, px, py
end

local function rowDist(e, px, py)
  if not (e and e.p and px) then return e and e.d end
  return dist(e.p, { px, py })
end

function QA.DrawArrows()
  if not frame then return end
  for i = 1, QA.ROWS do
    local b, e = rows[i], state.list[state.scroll + i]
    if e then
      local a, px, py = QA.ArrowAngle(e.p)
      b.arrow:SetShown(a ~= nil)
      if a then b.arrow:SetRotation(a) end
      b.dist:SetText(fmtDist(rowDist(e, px, py)))
    end
  end
  QA.DrawBig()
end

function QA.Draw()
  if not frame then return end
  local lvl = UnitLevel and UnitLevel("player") or 0
  -- 4.12.: s tlačítkem Zóna je v liště míň místa -> sbalený panel „Questy lvl N“, rozbalený jen „lvl N“
  ui.title:SetText(tx(DB.collapsed and string.format("Questy |cffaaaaaalvl %d|r", lvl)
    or string.format("|cffaaaaaalvl|r %d", lvl)))
  ui.zoneBtn:SetText(tx(DB.zone and "|cffff9933Zóna|r" or "Zóna"))
  if DB.zone and not DB.dungeon then
    local nTake, nLog = 0, 0
    for _, e in ipairs(state.list) do if e.kind == "take" then nTake = nTake + 1 else nLog = nLog + 1 end end
    ui.stripText:SetText(tx(string.format("%s  |cffffffffv logu %d · k vzetí %d|r", QA.ZoneName(DB.zone), nLog, nTake)))
  end
  ui.sort:SetText(tx(QA.SortMode() == "near" and "Nejblíž" or "Nejlepší"))
  ui.arrowBtn:SetText(tx(DB.arrow == false and "|cff888888Šipka|r" or "|cff40ff40Šipka|r"))
  ui.dungBtn:SetText(tx(DB.dungeon and "|cffff9933Dungeon|r" or "Dungeon"))
  local D = QA.Data()
  local dg = DB.dungeon and D and D.dung and D.dung[DB.dungeon]
  if dg then
    local p = state.dprog or { ready = 0, total = 0, done = 0 }
    ui.stripText:SetText(tx(string.format("%s  |cffffffffpřipraveno %d / %d|r%s", dg.n, p.ready, p.total,
      p.done > 0 and ("  |cff999999(hotovo " .. p.done .. ")|r") or "")))
  end
  local n = #state.list
  if state.sel > n then state.sel = 0 end
  if state.sel > 0 then
    if state.sel < state.scroll + 1 then state.scroll = state.sel - 1 end
    if state.sel > state.scroll + QA.ROWS then state.scroll = state.sel - QA.ROWS end
  end
  state.scroll = math.max(0, math.min(state.scroll, math.max(0, n - QA.ROWS)))
  for i = 1, QA.ROWS do
    local b, idx = rows[i], state.scroll + i
    local e = state.list[idx]
    b:SetShown(e ~= nil and not DB.collapsed)
    if e then
      b.sel:SetShown(idx == state.sel)
      b.bar:SetShown(idx == state.sel)
      -- reproduktor jen u vybraného questu s nahrávkou; zeleně = hraje
      local hasV = idx == state.sel and QA.HasVoice(e.id)
      b.voice:SetShown(hasV)
      if hasV then
        local V = QA.Voice()
        local on = state.voiceId == e.id and V.IsPlaying and select(2, pcall(V.IsPlaying)) == true
        b.voice.tex:SetVertexColor(on and 0.3 or 1, 1, on and 0.3 or 1)
      end
      b.name:SetText(tx(string.format("[%d] %s", e.level, e.name)))
      b.name:SetTextColor(levelColor(e.level))
      b.xp:SetText(e.xp > 0 and (e.xp .. " XP") or "")
      -- 3.12.: bez „N min, X XP/min“ – odhad času byl moc hrubý, matl víc, než pomáhal
      -- celá cesta, když je výrazně delší než k dalšímu bodu (VZÍT tady, ale úkol je jinde)
      local more = e.route and e.d and e.route > e.d * 1.5 + 50
      -- dungeon: předquest -> pro který quest do dungeonu
      local extra = e.forq and (" |cffaaaaaa> " .. e.forq .. "|r")
        or (more and (" |cffaaaaaa(celkem " .. fmtDist(e.route) .. ")|r")) or ""
      if e.kind == "ready" then
        -- 4.12.: postup úkolů a kam vede šipka (k úkolu před dungeonem / ke vchodu)
        -- venku: kam vede šipka; v dungeonu (bez polohy): koho zabít / z čeho padá
        local where = e.src
        if not e.inside then where = (e.atObj and "u " or "vchod ") .. (e.target or "?") end
        b.info:SetText(tx(string.format("%s %s",
          e.prog or "|cff40ff40PŘIPRAVENO|r", where and ("|cffaaaaaa- " .. where .. "|r") or "")))
      else
        local goal = e.kind == "do" and QA.GoalText(e)
        b.info:SetText(tx(goal and (goal .. extra) or string.format("%s %s%s", KIND[e.kind] or "", e.target or "?", extra)))
      end
    end
  end
  QA.DrawArrows()
  ui.status:SetShown(n == 0 and not DB.collapsed)
  ui.status:SetText(tx(state.why or "počítám…"))
  local e = state.list[state.sel]
  ui.map:SetEnabled(e ~= nil)   -- i bez místa (POZDĚJI): mapa s detailem questu
  QA.UpdatePin()   -- značka na mapě/minimapě podle výběru (jen když se změní)
end

-- Blizzard tracker „All Objectives“ (3.12.): když se v Questie vypne jeho tracker, hra ukáže svůj. Schová se
-- funkcí Questie (QuestieCompat.HideWatchFrame – na Forever v boji jen zprůhlední, schová po boji, bez taintu).
-- Bez Questie se nesahá na nic: Blizzard tracker je pak jediný tracker hráče.
-- DB.blizzTracker = true -> nechat Blizzard tracker být (/qa tracker)
-- 4.12.: vlastní schování trackeru hry (All Objectives) – Questie už není (dřív ho schovával Questie a tady se
-- jen volal jeho QuestieCompat). Postup jako Questie na Forever: průhlednost hned (není chráněná, platí i v boji),
-- Hide/Show až mimo boj (tracker může být chráněný), háček na OnShow – hra ho občas sama ukáže znovu.
local trk = { hide = false, hooked = false }
QA.trk = trk
function QA.TrackerApply()
  local f = _G.ObjectiveTrackerFrame
  if not f then return end
  if trk.hide then pcall(f.SetAlpha, f, 0) end
  local combat = InCombatLockdown and InCombatLockdown()
  if combat and (not trk.hide or (f.IsProtected and f:IsProtected())) then
    if trk.ev then trk.ev:RegisterEvent("PLAYER_REGEN_ENABLED") end
    return
  end
  if trk.ev then trk.ev:UnregisterEvent("PLAYER_REGEN_ENABLED") end
  if trk.hide then
    pcall(f.Hide, f)
  else
    pcall(f.SetAlpha, f, 1)
    pcall(f.Show, f)
  end
end
function QA.ApplyBlizzTracker(force)
  local f = _G.ObjectiveTrackerFrame
  if not f then return end
  if not trk.ev and CreateFrame then
    trk.ev = CreateFrame("Frame")
    trk.ev:SetScript("OnEvent", function() QA.TrackerApply() end)
  end
  if DB.blizzTracker then
    if trk.hide then trk.hide = false; QA.TrackerApply() end
    return
  end
  if trk.hide and not force and not f:IsShown() then return end   -- už schovaný (volá se při každém přepočtu)
  trk.hide = true
  if not trk.hooked and f.HookScript then
    trk.hooked = true
    f:HookScript("OnShow", function() if trk.hide then QA.TrackerApply() end end)
  end
  QA.TrackerApply()
end

function QuestAdvisor_ToggleBlizzTracker()
  DB.blizzTracker = (not DB.blizzTracker) or nil
  QA.ApplyBlizzTracker(true)
  print(tx("QuestAdvisor: Blizzard tracker (All Objectives) " .. (DB.blizzTracker and "zobrazen" or "schován")))
end

-- po odevzdání questu (3.12.): když není nic vybráno (odevzdaný byl vybraný, nebo nebylo vybráno nic), vybrat
-- jeho pokračování (navazující quest v seznamu), jinak první quest v pořadí. Jiný vybraný quest zůstává.
function QA.AutoSelect()
  local t = state.turnedIn
  if not t then return end
  state.turnedIn = nil
  if state.sel ~= 0 or #state.list == 0 then return end
  local D = QA.Data()
  local tq = D and D.q[t]
  local pick = 1
  for i, e in ipairs(state.list) do
    local q = D and D.q[e.id]
    local follows = tq and tq.nx == e.id
    for _, x in ipairs((q and (q.p1 or q.pg)) or {}) do if math.abs(x) == t then follows = true end end
    if follows then pick = i; break end
  end
  state.sel = pick
  QA.FocusInQuestie(state.list[pick])
end

function QA.Tick(el)
  state.arrowT = state.arrowT + (el or 0)
  state.listT = state.listT + (el or 0)
  if state.dirty or state.listT >= QA.LIST_EVERY then
    if QA.Ready() then
      -- uložený dungeon, který v datech už není (jiné klíče po aktualizaci dat) -> běžné questy
      local Dd = QA.Data()
      if DB.dungeon and not (Dd.dung and Dd.dung[DB.dungeon]) then DB.dungeon = nil; QA.Layout() end
      local selId = state.list[state.sel] and state.list[state.sel].id
      QA.Compute()
      -- výběr drží quest, ne pořadí (seznam se přeřazuje, jak jdeš); quest zmizel (odevzdaný) -> nic
      state.sel = 0
      if selId then
        for i, x in ipairs(state.list) do if x.id == selId then state.sel = i end end
      end
      QA.AutoSelect()
      QA.SyncFromQuestie()
      QA.ApplyBlizzTracker()
      QA.PinsBuild()
    else
      state.why = _G.QAData and "načítám…" or "chybí data questů (Quest\\QData.lua)"
    end
    state.dirty, state.listT, state.arrowT = false, 0, 0
    QA.Draw()
  elseif state.arrowT >= QA.ARROW_EVERY then
    state.arrowT = 0
    if QA.SyncFromQuestie() then QA.Draw() else QA.DrawArrows() end
  end
  QA.pins.miniT = QA.pins.miniT + (el or 0)
  if QA.pins.miniT >= 0.1 then QA.pins.miniT = 0; QA.MiniDraw() end
end

-- ===== questy na mapě a minimapě (4.12., dřív to dělalo Questie): ! = vzít, ? = odevzdat, tečka = úkol =====
-- Jen naše data: „!“ = questy, které nabízí panel (level, frakce, předchozí questy), „?“ a tečky = questy v logu.
-- Víc questů u jednoho NPC = jedna ikonka (tooltip vypíše všechny). Klik = vybrat quest v panelu (+ značka).
QA.pins = { list = {}, map = {}, mini = {}, miniT = 0, ver = 0, mapVer = -1 }
QA.PIN_ICON = { take = "Interface\\GossipFrame\\AvailableQuestIcon", turnin = "Interface\\GossipFrame\\ActiveQuestIcon",
                obj = "Interface\\COMMON\\Indicator-Yellow" }
QA.PIN_RANK = { turnin = 3, take = 2, obj = 1 }
-- průměr minimapy v yardech podle přiblížení (Classic): venku / uvnitř
QA.MINI_OUT = { [0] = 466.67, 400, 333.33, 266.67, 200, 133.33 }
QA.MINI_IN = { [0] = 300, 240, 180, 120, 80, 50 }
function QA.PinsOn() return DB and DB.mapPins ~= false end

function QA.PinsBuild()
  local by, list = {}, {}
  local D = QA.Data()
  if D and QA.PinsOn() then
    local log, doneQ = QA.QuestLog(), QA.Done()
    local function add(targets, kind, id, q, cap)
      for _, t in ipairs(targets or {}) do
        for n, p in ipairs(t.pts or {}) do
          if cap and n > cap then break end
          local pin = by[p]
          if not pin then pin = { p = p, kind = kind, qs = {} }; by[p] = pin; list[#list + 1] = pin end
          if QA.PIN_RANK[kind] > QA.PIN_RANK[pin.kind] then pin.kind = kind end
          local dup = false
          for _, x in ipairs(pin.qs) do if x.id == id and x.kind == kind then dup = true end end
          if not dup then
            pin.qs[#pin.qs + 1] = { id = id, kind = kind, name = q.n or ("quest " .. id), level = q.lv or 0, target = t.name }
          end
        end
      end
    end
    -- 4.12.: místa úkolů ne (hra je ukazuje sama, tečky zaplavily mapu) – jen ! a ?
    for id, l in pairs(log) do
      local q = D.q[id]
      if q and l.complete and not l.failed and not doneQ[id] and not (DB.hidden and DB.hidden[id]) then
        add(QA.FinisherTargets(q), "turnin", id, q)
      end
    end
    for _, g in ipairs(state.givers or {}) do add(QA.StarterTargets(g.q), "take", g.id, g.q) end
  end
  QA.pins.list = list
  QA.pins.ver = QA.pins.ver + 1
  QA.MapDraw()
end

local PIN_KIND_TEXT = { take = "|cffffd200vzít|r", turnin = "|cff40ff40odevzdat|r", obj = "|cffaaaaaaúkol|r" }
function QA.PinEnter(self)
  local pin = self.pin
  if not (pin and GameTooltip) then return end
  GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
  local first = pin.qs[1]
  GameTooltip:AddLine(tx(first and first.target or "?"), 1, 0.82, 0)
  for _, x in ipairs(pin.qs) do
    GameTooltip:AddLine(tx(string.format("%s  [%d] %s", PIN_KIND_TEXT[x.kind] or "", x.level, x.name)), 1, 1, 1)
  end
  GameTooltip:AddLine(tx("|cff888888klik = vybrat v panelu questů|r"))
  GameTooltip:Show()
end
function QA.PinLeave() if GameTooltip then GameTooltip:Hide() end end
function QA.PinClick(self)
  local x = self.pin and self.pin.qs[1]
  if not x then return end
  for i, e in ipairs(state.list) do
    if e.id == x.id then QA.Select(i, true); QA.UpdatePin(true); return end
  end
end

function QA.NewPin(parent)
  local b = CreateFrame("Button", nil, parent)
  -- tmavý kroužek pod ikonou: vidět i na modré oblasti questu a žluté krajině (4.12.)
  b.bg = b:CreateTexture(nil, "ARTWORK")
  b.bg:SetPoint("CENTER")
  b.bg:SetTexture("Interface\\CHARACTERFRAME\\TempPortraitAlphaMask")
  pcall(b.bg.SetVertexColor, b.bg, 0, 0, 0, 0.65)
  b.tex = b:CreateTexture(nil, "OVERLAY")
  b.tex:SetAllPoints()
  b:SetScript("OnEnter", QA.PinEnter)
  b:SetScript("OnLeave", QA.PinLeave)
  b:SetScript("OnClick", QA.PinClick)
  return b
end

-- velká mapa: ikonky na mapě zóny, kterou mapa ukazuje (jako ikonky přístavů modulu Cesty)
function QA.MapDraw()
  local pool = QA.pins.map
  local W = _G.WorldMapFrame
  local sc = W and type(W.ScrollContainer) == "table" and W.ScrollContainer
  local child = sc and type(sc.Child) == "table" and sc.Child
  local mapID = child and W:IsShown() and W.GetMapID and W:GetMapID()
  local used = 0
  if type(mapID) == "number" and QA.PinsOn() then
    local w, h = child:GetWidth(), child:GetHeight()
    if type(w) == "number" and type(h) == "number" and w > 0 and h > 0 then
      local scale = 1
      local cs = sc.GetCanvasScale and sc:GetCanvasScale()
      if type(cs) == "number" then scale = 1 / math.max(0.1, cs) end
      local fl = child.GetFrameLevel and child:GetFrameLevel()
      local level = math.min((type(fl) == "number" and fl or 1) + 2000, 9000)
      for _, pin in ipairs(QA.pins.list) do
        local p = pin.p
        if p[4] == mapID then
          used = used + 1
          local b = pool[used] or QA.NewPin(child)
          pool[used] = b
          b.pin = pin
          -- nejvýš na mapě: modrá oblast sledovaného questu a ikonky hry se kreslily přes „!“ (4.12.)
          pcall(b.SetFrameStrata, b, "DIALOG")
          pcall(b.SetFrameLevel, b, level + QA.PIN_RANK[pin.kind])
          local size = 28 * scale
          b:SetSize(size, size)
          b.bg:SetSize(size * 0.8, size * 0.8)
          b:ClearAllPoints()
          b:SetPoint("CENTER", child, "TOPLEFT", p[5] / 100 * w, -p[6] / 100 * h)
          b.tex:SetTexture(QA.PIN_ICON[pin.kind])
          b:Show()
        end
      end
    end
  end
  for i = used + 1, #pool do pool[i]:Hide(); pool[i].pin = nil end
end

function QA.HookMap()
  local W = _G.WorldMapFrame
  if QA.pins.hooked or not W then return end
  QA.pins.hooked = true
  pcall(W.HookScript, W, "OnShow", QA.MapDraw)
  pcall(W.HookScript, W, "OnHide", QA.MapDraw)
  if hooksecurefunc then
    pcall(hooksecurefunc, W, "OnMapChanged", QA.MapDraw)
    local sc = W.ScrollContainer
    if sc then pcall(hooksecurefunc, sc, "SetZoomTarget", QA.MapDraw) end
  end
end

-- minimapa: ikonky v dosahu kolem hráče (počítá se z polohy, natočení jen při „otáčet minimapu“)
QA.MINI_MAX = 60
function QA.MiniDraw()
  local pool = QA.pins.mini
  local mm = _G.Minimap
  local used = 0
  local px, py, pinst = QA.PlayerPos()
  if mm and px and QA.PinsOn() and #QA.pins.list > 0 then
    local zoom = (mm.GetZoom and mm:GetZoom()) or 0
    local inside = IsIndoors and IsIndoors()
    local diam = (inside and QA.MINI_IN or QA.MINI_OUT)[zoom] or 466.67
    local r = diam / 2
    local half = (mm:GetWidth() or 140) / 2
    local rot = GetCVar and GetCVar("rotateMinimap") == "1"
    local f = rot and GetPlayerFacing and GetPlayerFacing() or 0
    local cs, sn = math.cos(f), math.sin(f)
    for _, pin in ipairs(QA.pins.list) do
      local p = pin.p
      if p[3] == pinst then
        local sx, sy = px - p[1], p[2] - py   -- na východ / na sever kladně
        if sx * sx + sy * sy <= r * r * 0.9 and used < QA.MINI_MAX then
          if rot then sx, sy = sx * cs + sy * sn, -sx * sn + sy * cs end
          used = used + 1
          local b = pool[used] or QA.NewPin(mm)
          pool[used] = b
          b.pin = pin
          pcall(b.SetFrameLevel, b, ((mm.GetFrameLevel and mm:GetFrameLevel()) or 1) + 5 + QA.PIN_RANK[pin.kind])
          local size = 18
          b:SetSize(size, size)
          b.bg:SetSize(size * 0.8, size * 0.8)
          b:ClearAllPoints()
          b:SetPoint("CENTER", mm, "CENTER", sx / r * half, sy / r * half)
          b.tex:SetTexture(QA.PIN_ICON[pin.kind])
          b:Show()
        end
      end
    end
  end
  for i = used + 1, #pool do pool[i]:Hide(); pool[i].pin = nil end
end

-- výpis do snímku /fh foto (FHHubDB.debug): ikonky na mapě hráče a proč questy zóny „!“ nemají
FH.DUMP_EXTRA = FH.DUMP_EXTRA or {}
FH.DUMP_EXTRA[#FH.DUMP_EXTRA + 1] = function()
  local D = QA.Data()
  if not D then return { "questy na mapě: data nejsou" } end
  -- otevřená mapa světa (zóna, kterou si prohlížíš), jinak mapa, kde stojíš
  local W = _G.WorldMapFrame
  local mapID = W and W:IsShown() and W.GetMapID and W:GetMapID()
  if type(mapID) ~= "number" then mapID = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player") end
  local plvl = UnitLevel and UnitLevel("player") or 0
  local n = { take = 0, turnin = 0 }
  for _, p in ipairs(QA.pins.list) do n[p.kind] = (n[p.kind] or 0) + 1 end
  local L = { string.format("questy na mapě (%s): ! %d  ? %d  zadavatelů %d  level %d  mapa hráče %s",
    QA.PinsOn() and "zapnuto" or "VYPNUTO", n.take, n.turnin, #(state.givers or {}), plvl, tostring(mapID)) }
  local pinned = {}
  for _, p in ipairs(QA.pins.list) do
    if p.p[4] == mapID then
      for _, x in ipairs(p.qs) do pinned[x.id] = true end
      if #L < 30 then
        local x = p.qs[1]
        L[#L + 1] = string.format("%s %.0f,%.0f [%d] %s – %s", p.kind == "take" and "!" or "?", p.p[5], p.p[6],
          x.level, x.name, x.target or "?")
      end
    end
  end
  -- questy se zadavatelem na téhle mapě bez ikonky: důvod
  local log, doneQ, avail = QA.QuestLog(), QA.Done(), {}
  for _, id in ipairs(QA.Available(log)) do avail[id] = true end
  local why = {}
  for id, q in pairs(D.q) do
    if not pinned[id] and not doneQ[id] and not log[id] then
      local here = false
      for _, t in ipairs(QA.StarterTargets(q)) do
        for _, p in ipairs(t.pts or {}) do if p[4] == mapID then here = true; break end end
        if here then break end
      end
      if here then
        local r = not avail[id] and "nedostupný (předquest/rasa/třída/level)"
          or (plvl > 0 and (q.lv or 0) >= plvl + 5) and "červený"
          or skipQuest(id, q) and "skupinový/dungeon/skrytý"
          or QA.IsTrivial(q.lv, plvl) and "šedý"
          or (DB.hidden and DB.hidden[id]) and "skrytý ručně" or "jiný kontinent / bez polohy?"
        why[#why + 1] = string.format("  [%d] %s (%d): %s", q.lv or 0, q.n or "?", id, r)
      end
    end
  end
  table.sort(why)
  L[#L + 1] = string.format("bez ! na této mapě: %d", #why)
  for i = 1, math.min(#why, 40) do L[#L + 1] = why[i] end
  return L
end

function QuestAdvisor_TogglePins()
  if not DB then return end
  DB.mapPins = DB.mapPins == false and true or false
  QA.PinsBuild()
  QA.MiniDraw()
end

-- ===== velká šipka uprostřed obrazovky (3.12.) =====
-- ukazuje směr k dalšímu kroku vybraného questu (jako navigace): zelená = jdeš správně (±20°),
-- pod ní vzdálenost a název; na místě (do 12 yd) jen „Jsi na místě“. Přetažením se přesune.
function QA.BuildBig()
  local big = CreateFrame("Frame", "QuestAdvisorArrow", UIParent)
  big:SetSize(220, 130)
  big:SetFrameStrata("LOW")
  local pos = DB.arrowPos
  if pos then big:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4]) else big:SetPoint("CENTER", UIParent, "CENTER", 0, 190) end
  big:SetMovable(true)
  big:SetClampedToScreen(true)
  big:EnableMouse(true)
  big:RegisterForDrag("LeftButton")
  big:SetScript("OnDragStart", function(self) self:StartMoving() end)
  big:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, rp, x, y = self:GetPoint()
    DB.arrowPos = { p, rp, x, y }
  end)
  big.arrow = big:CreateTexture(nil, "OVERLAY")
  big.arrow:SetSize(78, 78)
  big.arrow:SetPoint("TOP", 0, 0)
  big.arrow:SetTexture("Interface\\Minimap\\MinimapArrow")
  big.dist = text(big, 20, 1, 1, 1)
  big.dist:SetPoint("TOP", big.arrow, "BOTTOM", 0, 2)
  big.dist:SetJustifyH("CENTER")
  big.name = text(big, 13, 1, 0.82, 0)
  big.name:SetPoint("TOP", big.dist, "BOTTOM", 0, -2)
  big.name:SetWidth(220)
  big.name:SetJustifyH("CENTER")
  big:Hide()
  return big
end

local function norm(a)
  a = a % (2 * math.pi)
  if a > math.pi then a = a - 2 * math.pi end
  return a
end

function QA.DrawBig()
  local big = ui.big
  if not big then return end
  local e = state.list[state.sel]
  local a, px, py
  if e then a, px, py = QA.ArrowAngle(e.p) end
  local show = frame and frame:IsShown() and DB.arrow ~= false and a ~= nil
  big:SetShown(show and true or false)
  if not show then return end
  local d = rowDist(e, px, py) or 0
  local here = d < 12
  big.arrow:SetShown(not here)
  if not here then
    big.arrow:SetRotation(a)
    if math.abs(norm(a)) < 0.35 then big.arrow:SetVertexColor(0.3, 1, 0.3) else big.arrow:SetVertexColor(1, 0.85, 0.2) end
  end
  big.dist:SetText(tx(here and "Jsi na místě" or fmtDist(d)))
  big.name:SetText(tx(string.format("%s %s", KIND[e.kind] or "", e.target or e.name)))
end

function QuestAdvisor_ToggleArrow()
  DB.arrow = DB.arrow == false and true or false
  QA.Draw()   -- barva tlačítka + šipka
end

-- ===== akce (tlačítka, klávesy, /qa) =====

-- Skrýt / Zobrazit (tlačítko, klávesa, /qa): sbalí panel na jeden řádek a zpět; nikdy nezmizí úplně
function QuestAdvisor_Toggle()
  build()
  DB.collapsed = not DB.collapsed
  frame:Show()
  QA.Layout()
  state.dirty = true
  QA.Draw()
end

-- ===== výběr = „Focus Quest“ v Questie (oběma směry, 3.12.) =====
-- Questie si zaměřený quest drží v Questie.db.char.TrackerFocus (tracker ho zvýrazní, ostatní ikonky na
-- mapě ztlumí). Vybereš quest tady -> zaměří se v Questie; zaměříš ho v Questie -> vybere se tady.
-- Quest, který ještě nemáš (VZÍT), Questie zaměřit neumí – pak se Questie nechá být.
function QA.QuestieFocus()
  local Q = _G.Questie
  return Q and Q.db and Q.db.char and Q.db.char.TrackerFocus or nil
end

function QA.FocusInQuestie(e)
  local TU = mod("TrackerUtils")
  if not (e and e.kind ~= "take" and TU and TU.FocusQuest) then return false end
  if QA.QuestieFocus() == e.id then return true end
  local ok, done = pcall(TU.FocusQuest, TU, e.id)
  if ok and done then
    local QQ = mod("QuestieQuest")
    if QQ and QQ.ToggleQuestNotes then pcall(QQ.ToggleQuestNotes, false) end
    local CQ, T = mod("QuestieCombatQueue"), mod("QuestieTracker")
    if CQ and CQ.Queue and T and T.Update then pcall(CQ.Queue, CQ, function() T:Update() end) end
  end
  state.qFocus = QA.QuestieFocus()
  return ok and done or false
end

-- zaměřený quest v Questie se změnil (klik v trackeru) -> vybrat ho i tady
function QA.SyncFromQuestie()
  local f = QA.QuestieFocus()
  if f == state.qFocus then return false end
  local old = state.qFocus
  state.qFocus = f
  if not f then
    -- v Questie dal „Unfocus“ -> zrušit výběr i tady (jen když byl vybraný ten samý quest)
    local e = state.list[state.sel]
    if e and e.id == old then state.sel = 0; return true end
    return false
  end
  for i, x in ipairs(state.list) do
    if x.id == f then state.sel = i; return true end
  end
  return false
end

-- vybrat řádek (klik / klávesa): výběr i zaměření v Questie; klik na už vybraný = zrušit výběr
function QA.Select(idx, noToggle)
  local n = #state.list
  if n == 0 then return end
  idx = math.max(1, math.min(n, idx))
  if idx == state.sel and not noToggle then return QuestAdvisor_Clear() end
  state.sel = idx
  QA.FocusInQuestie(state.list[state.sel])
  QA.Draw()
end

-- zrušit výběr: žádný řádek, žádná velká šipka; v Questie zrušit zaměření, když patřilo tomuhle questu
function QuestAdvisor_Clear()
  local e = state.list[state.sel]
  state.sel = 0
  if e and QA.QuestieFocus() == e.id then
    local TU, QQ = mod("TrackerUtils"), mod("QuestieQuest")
    if TU and TU.UnFocus then pcall(TU.UnFocus, TU) end
    if QQ and QQ.ToggleQuestNotes then pcall(QQ.ToggleQuestNotes, true) end
    local CQ, T = mod("QuestieCombatQueue"), mod("QuestieTracker")
    if CQ and CQ.Queue and T and T.Update then pcall(CQ.Queue, CQ, function() T:Update() end) end
  end
  state.qFocus = QA.QuestieFocus()
  QA.Draw()
end

function QuestAdvisor_Move(step)
  local n = #state.list
  if n == 0 then return end
  if state.sel == 0 then return QA.Select(step > 0 and 1 or n, true) end
  QA.Select(((state.sel - 1 + step) % n) + 1, true)
end

function QuestAdvisor_CycleSort()
  DB.sort = QA.SortMode() == "near" and "best" or "near"
  state.scroll, state.dirty = 0, true   -- výběr zůstane na stejném questu (přemapuje se při přepočtu)
  if frame then QA.Draw() end
end

-- otevře mapu na zóně cíle a dá tam špendlík (Blizzard „user waypoint“), nic dalšího
-- značka (Blizzard „user waypoint“) na cíli vybraného questu – na mapě i minimapě (3.12.: hned při výběru,
-- ne až po tlačítku Mapa). Přesune se, když se cíl změní (o 1 % mapy); zruší se se zrušením výběru,
-- ale jen naše značka (state.pinKey) – vlastní značku hráče bez výběru nemaže.
function QA.UpdatePin(force)
  local e = state.list[state.sel]
  if not (C_Map and C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates) then return end
  if not (e and e.p and e.p[4]) then
    if state.pinKey then
      state.pinKey = nil
      if C_Map.ClearUserWaypoint then pcall(C_Map.ClearUserWaypoint) end
    end
    return
  end
  local ST = C_SuperTrack
  -- 4.12. (uživatele špendlík pořád na mapě štval): quest v logu = BEZ špendlíku, jen sledovaný quest hry
  -- (mapa hry zvýrazní ten samý, šipku dělá náš panel); špendlík jen u questu k vzetí (zadavatel)
  if e.kind ~= "take" then
    if state.pinKey then
      state.pinKey = nil
      if C_Map.ClearUserWaypoint then pcall(C_Map.ClearUserWaypoint) end
    end
    if ST and ST.SetSuperTrackedQuestID and (state.ownTrack ~= e.id or force) then
      state.ownTrack = e.id
      pcall(ST.SetSuperTrackedQuestID, e.id)
    end
    return
  end
  local map, x, y = e.p[4], e.p[5] / 100, e.p[6] / 100
  local key = map .. ":" .. math.floor(e.p[5]) .. ":" .. math.floor(e.p[6])
  if key == state.pinKey and not force then return end
  state.pinKey = key
  pcall(C_Map.SetUserWaypoint, UiMapPoint.CreateFromCoordinates(map, x, y))
  if ST and ST.SetSuperTrackedUserWaypoint then pcall(ST.SetSuperTrackedUserWaypoint, true) end
end

-- klik na quest na mapě / v logu hry (sledovaný quest hry) -> ten samý vybrat v našem panelu
function QA.OnSuperTrack()
  local ST = C_SuperTrack
  local id = ST and ST.GetSuperTrackedQuestID and ST.GetSuperTrackedQuestID()
  if type(id) ~= "number" or id <= 0 or id == state.ownTrack then return end
  state.ownTrack = id
  local cur = state.list[state.sel]
  if cur and cur.id == id then return end
  for i, e in ipairs(state.list) do
    if e.id == id then QA.Select(i, true); return end
  end
end

function QuestAdvisor_ShowOnMap()
  local e = state.list[state.sel]
  if not e then return end
  if e.p then QA.UpdatePin(true) end
  if WorldMapFrame then
    if not WorldMapFrame:IsShown() and ToggleWorldMap then pcall(ToggleWorldMap) end
    if e.p and WorldMapFrame.SetMapID then pcall(WorldMapFrame.SetMapID, WorldMapFrame, e.p[4]) end
  end
  QA.ShowMapDetail(e)   -- 3.12.: k mapě i detail questu
end

-- ===== detail questu u mapy (3.12.: „vidím jen mapu, ne popis questu“) =====

-- popis a úkol z quest logu hry (jen quest v logu): vybrat ho v logu, přečíst, předchozí výběr vrátit
function QA.QuestText(id)
  if not GetQuestLogQuestText then return nil end
  local C = C_QuestLog
  local idx, last, restore
  if C and C.GetLogIndexForQuestID and C.SetSelectedQuest then
    idx = C.GetLogIndexForQuestID(id)
    if not idx then return nil end
    last = C.GetSelectedQuest and C.GetSelectedQuest()
    C.SetSelectedQuest(id)
    restore = function() if last then pcall(C.SetSelectedQuest, last) end end
  elseif GetQuestLogIndexByID and SelectQuestLogEntry then
    idx = GetQuestLogIndexByID(id)
    if not idx or idx == 0 then return nil end
    last = GetQuestLogSelection and GetQuestLogSelection()
    SelectQuestLogEntry(idx)
    restore = function() if last and last > 0 then pcall(SelectQuestLogEntry, last) end end
  else
    return nil
  end
  local ok, desc, obj = pcall(GetQuestLogQuestText, idx)
  restore()
  if not ok then return nil end
  return desc, obj
end

local function npcNames(t)
  local D, out = QA.Data(), {}
  for _, id in ipairs((t and t[1]) or {}) do local n = D.n[id]; if n and n.n then out[#out + 1] = n.n end end
  for _, id in ipairs((t and t[2]) or {}) do local o = D.o[id]; if o and o.n then out[#out + 1] = o.n end end
  return table.concat(out, ", ")
end

-- texty detailu: nadpis a tělo (úkol s postupem, popis, kdo zadává / kde odevzdat, poznámka k dungeonu, XP)
function QA.DetailText(e)
  local D = QA.Data()
  local q = D and D.q[e.id] or {}
  local Y = "|cffffd200"
  local lines = {}
  local function add(s) lines[#lines + 1] = s end
  add(string.format("%s %s%s", KIND[e.kind] or "", e.target or "?", e.d and ("  |cffaaaaaa(" .. fmtDist(e.d) .. ")|r") or ""))
  if e.forq then add("|cffaaaaaapředquest pro: " .. e.forq .. "|r") end
  -- úkol: z logu s postupem, jinak z dat (QuestieDB / OneForAll)
  local objs = C_QuestLog and C_QuestLog.GetQuestObjectives and QA.QuestLog()[e.id] and C_QuestLog.GetQuestObjectives(e.id)
  local desc, objText = nil, nil
  if QA.QuestLog()[e.id] then desc, objText = QA.QuestText(e.id) end
  local ot = {}
  if type(objText) == "string" and objText ~= "" then ot[1] = objText
  else
    for _, s in ipairs(type(q.ot) == "table" and q.ot or { q.ot }) do if type(s) == "string" and s ~= "" then ot[#ot + 1] = s end end
  end
  local dq = D and D.dq and D.dq[e.id]
  if #ot == 0 and dq and dq.ob then ot[1] = dq.ob end
  if #ot > 0 or (type(objs) == "table" and #objs > 0) then
    add("")
    add(Y .. "Úkol|r")
    for _, s in ipairs(ot) do add(s) end
    for _, o in ipairs(type(objs) == "table" and objs or {}) do
      if o.text and o.text ~= "" then add((o.finished and "|cff40ff40" or "|cffffffff") .. "- " .. o.text .. "|r") end
    end
  end
  if type(desc) == "string" and desc ~= "" then
    add("")
    add(Y .. "Popis|r")
    add("|cffdddddd" .. desc .. "|r")
  end
  add("")
  local giver, fin = npcNames(q.s), npcNames(q.f)
  if giver ~= "" then add(Y .. "Zadává:|r " .. giver) end
  if fin ~= "" then add(Y .. "Odevzdat:|r " .. fin) end
  if dq and dq.pk and giver == "" then add(Y .. "Vzít:|r " .. dq.pk) end
  if dq and dq.nt then add(Y .. "Pozor:|r " .. dq.nt) end
  if (e.xp or 0) > 0 then add("|cff99d9ff" .. e.xp .. " XP|r") end
  return string.format("[%d] %s", e.level or 0, e.name or "?"), table.concat(lines, "\n")
end

local MD_W = 330
function QA.ShowMapDetail(e)
  local f = state.mapDetail
  local parent = _G.WorldMapFrame or UIParent
  if not f then
    f = CreateFrame("Frame", "QuestAdvisorMapDetail", parent)
    f:SetSize(MD_W, 200)
    if f.SetToplevel then f:SetToplevel(true) end
    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.03, 0.03, 0.05, 0.88)
    local top = f:CreateTexture(nil, "BORDER")
    top:SetPoint("TOPLEFT"); top:SetPoint("TOPRIGHT"); top:SetHeight(2)
    top:SetColorTexture(1, 0.82, 0, 0.7)
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    f.title:SetPoint("TOPLEFT", 10, -10)
    f.title:SetWidth(MD_W - 50)
    f.title:SetJustifyH("LEFT")
    f.body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.body:SetPoint("TOPLEFT", 10, -38)
    f.body:SetWidth(MD_W - 20)
    f.body:SetJustifyH("LEFT")
    if f.body.SetWordWrap then f.body:SetWordWrap(true) end
    if f.body.SetMaxLines then f.body:SetMaxLines(40) end
    f.close = smallButton("X", 26, function() f:Hide() end, "Zavřít detail", f)
    f.close:SetPoint("TOPRIGHT", -6, -6)
    state.mapDetail = f
  end
  if f:GetParent() ~= parent then f:SetParent(parent) end
  f:SetFrameStrata((parent.GetFrameStrata and parent:GetFrameStrata()) or "HIGH")
  if parent.GetFrameLevel and f.SetFrameLevel then f:SetFrameLevel((parent:GetFrameLevel() or 1) + 50) end
  f:ClearAllPoints()
  f:SetPoint("TOPLEFT", parent, "TOPLEFT", 14, -70)
  local title, body = QA.DetailText(e)
  f.title:SetText(tx(title))
  f.title:SetTextColor(levelColor(e.level or 0))
  f.body:SetText(tx(body))
  local h = tonumber(f.body.GetStringHeight and f.body:GetStringHeight()) or 0
  f:SetHeight(math.max(80, math.min(560, h + 52)))
  f.id = e.id
  f:Show()
end

-- ===== nabídka na pravé tlačítko (3.12.) =====

-- opustit quest: stejně jako nabídka trackeru Questie – vybrat v logu, označit k opuštění a ukázat
-- potvrzovací okno hry (ABANDON_QUEST); opustí se až tvým potvrzením v okně. Přímo herní API (moderní
-- C_QuestLog, záložně staré), stejné převody jako QuestieCompat.
function QA.Abandon(id)
  local C = C_QuestLog
  if not StaticPopup_Show then return false end
  local setAbandon = SetAbandonQuest or (C and C.SetAbandonQuest)
  if not setAbandon then return false end
  local last
  if C and C.SetSelectedQuest and C.GetLogIndexForQuestID then
    if not C.GetLogIndexForQuestID(id) then return false end
    last = C.GetSelectedQuest and C.GetSelectedQuest()
    C.SetSelectedQuest(id)
  elseif GetQuestLogIndexByID and SelectQuestLogEntry then
    local i = GetQuestLogIndexByID(id)
    if not i or i == 0 then return false end
    last = GetQuestLogSelection and GetQuestLogSelection()
    SelectQuestLogEntry(i)
    last = last and -last   -- záporné = index v logu (staré API)
  else
    return false
  end
  setAbandon()
  local name = (GetAbandonQuestName and GetAbandonQuestName()) or (C and C.GetAbandonQuestName and C.GetAbandonQuestName())
    or (QA.QuestLog()[id] or {}).title or ""
  local items = GetAbandonQuestItems and GetAbandonQuestItems()
  if not items and C and C.GetAbandonQuestItems then
    local names = {}
    for _, item in ipairs(C.GetAbandonQuestItems() or {}) do
      local n = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(item)) or (GetItemInfo and GetItemInfo(item))
      if n then names[#names + 1] = n end
    end
    items = #names > 0 and table.concat(names, ", ") or nil
  end
  if items then
    if StaticPopup_Hide then StaticPopup_Hide("ABANDON_QUEST") end
    StaticPopup_Show("ABANDON_QUEST_WITH_ITEMS", name, items)
  else
    if StaticPopup_Hide then StaticPopup_Hide("ABANDON_QUEST_WITH_ITEMS") end
    StaticPopup_Show("ABANDON_QUEST", name)
  end
  -- předchozí výběr v logu zpět (cíl opuštění si hra drží zvlášť)
  if last and last < 0 then pcall(SelectQuestLogEntry, -last)
  elseif last and last > 0 and C and C.SetSelectedQuest then pcall(C.SetSelectedQuest, last) end
  return true
end

-- český dabing z addonu WoWF.cz (3.12.): přehrát zadání questu. Veřejné API WoWF umí jen sledovat, proto
-- WowfCZVoice.PlayQuest – stejná funkce, kterou volá jejich /wowf play; vše v pcall (addon nemusí být)
function QA.Voice()
  local V = _G.WowfCZVoice
  return (V and V.PlayQuest and V.FirstClip) and V or nil
end

function QA.HasVoice(id)
  local V = QA.Voice()
  if not (V and id) then return false end
  local ok, clip = pcall(V.FirstClip, id)
  return ok and clip ~= nil
end

-- přehrát (zadání; když chybí, první namluvenou část); hraje-li právě, zastavit
function QA.PlayVoice(id)
  local V = QA.Voice()
  if not (V and id) then return false end
  if V.IsPlaying and V.Stop and V.IsPlaying() and state.voiceId == id then
    pcall(V.Stop)
    state.voiceId = nil
    return true
  end
  local ok, res = pcall(V.PlayQuest, id, "accept")
  if not (ok and res) then ok, res = pcall(V.PlayQuest, id) end
  state.voiceId = (ok and res) and id or nil
  return (ok and res) and true or false
end

function QuestAdvisor_PlayVoice()
  local e = state.list[state.sel]
  if e then QA.PlayVoice(e.id) end
end

-- skrýt quest z našeho seznamu (DB.hidden, pamatuje se); zpět přes nabídku „Zobrazit skryté“
function QA.HideQuest(id)
  DB.hidden = DB.hidden or {}
  DB.hidden[id] = true
  local e = state.list[state.sel]
  if e and e.id == id then QuestAdvisor_Clear() end
  state.dirty = true
end

function QA.MenuItems(idx)
  local e = state.list[idx]
  if not e then return {} end
  local items = { { text = tx(e.name), isTitle = true, notCheckable = true } }
  local function add(text, func) items[#items + 1] = { text = tx(text), notCheckable = true, func = func } end
  if idx == state.sel then add("Zrušit výběr", QuestAdvisor_Clear)
  else add("Vybrat", function() QA.Select(idx, true) end) end
  add("Ukázat na mapě", function() QA.Select(idx, true); QuestAdvisor_ShowOnMap() end)
  if QA.HasVoice(e.id) then add("Přehrát česky (dabing)", function() QA.PlayVoice(e.id) end) end
  if e.kind ~= "take" and e.kind ~= "wait" then add("|cffff6060Opustit quest|r", function() QA.Abandon(e.id) end) end
  add("Nezobrazovat v seznamu", function() QA.HideQuest(e.id) end)
  local n = 0
  for _ in pairs(DB.hidden or {}) do n = n + 1 end
  if n > 0 then add("Zobrazit skryté questy (" .. n .. ")", function() DB.hidden = nil; state.dirty = true end) end
  add("Zavřít", function() end)
  return items
end

-- vlastní jednoduchá nabídka (poslední záloha, když hra nemá MenuUtil ani EasyMenu): sloupec tlačítek u řádku
function QA.SimpleMenu(items, anchor)
  local m = state.simpleMenu
  if not m then
    m = CreateFrame("Frame", "QuestAdvisorSimpleMenu", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
    m:SetFrameStrata("DIALOG")
    m:SetClampedToScreen(true)
    if m.SetBackdrop then
      m:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
      m:SetBackdropColor(0, 0, 0, 0.9)
      m:SetBackdropBorderColor(0.5, 0.5, 0.5, 1)
    end
    m.btns = {}
    state.simpleMenu = m
  end
  for _, b in ipairs(m.btns) do b:Hide() end
  local h = 6
  for i, it in ipairs(items) do
    local b = m.btns[i]
    if not b then
      b = CreateFrame("Button", nil, m, "UIPanelButtonTemplate")
      b:SetSize(240, 30)
      m.btns[i] = b
    end
    b:ClearAllPoints()
    b:SetPoint("TOP", 0, -h)
    b:SetText(it.text or "")
    b:SetEnabled(not it.isTitle)
    b:SetScript("OnClick", function() m:Hide(); if it.func then it.func() end end)
    b:Show()
    h = h + 32
  end
  m:SetSize(252, h + 4)
  m:ClearAllPoints()
  if type(anchor) == "table" then m:SetPoint("TOPLEFT", anchor, "TOPRIGHT", 4, 0)
  else m:SetPoint("CENTER", UIParent, "CENTER") end
  m:Show()
end

-- nabídka u řádku: rozbalovací menu z knihovny Questie (stejné jako jeho tracker), když Questie je;
-- jinak menu hry (MenuUtil / EasyMenu), jinak vlastní jednoduchá
function QA.RowMenu(idx, anchor)
  if not state.list[idx] then return end
  QA.ShowMenu(QA.MenuItems(idx), anchor)
end

function QA.ShowMenu(items, anchor)
  local LDD = LibStub and LibStub("LibUIDropDownMenuQuestie-4.0", true)
  if LDD and LDD.EasyMenu and LDD.Create_UIDropDownMenu then
    state.menu = state.menu or LDD:Create_UIDropDownMenu("QuestAdvisorMenu", UIParent)
    LDD:EasyMenu(items, state.menu, anchor or "cursor", 0, 0, "MENU")
  elseif MenuUtil and MenuUtil.CreateContextMenu then
    MenuUtil.CreateContextMenu(anchor or UIParent, function(_, root)
      for _, it in ipairs(items) do
        if it.isTitle then root:CreateTitle(it.text) else root:CreateButton(it.text, it.func) end
      end
    end)
  elseif EasyMenu and UIDropDownMenu_Initialize then
    state.menu = state.menu or CreateFrame("Frame", "QuestAdvisorMenu", UIParent, "UIDropDownMenuTemplate")
    EasyMenu(items, state.menu, anchor or "cursor", 0, 0, "MENU")
  else
    QA.SimpleMenu(items, anchor)
  end
end

-- klávesa (Steam Input): nabídka k vybranému questu, u jeho řádku
function QuestAdvisor_Menu()
  if state.sel == 0 or DB.collapsed then return end
  QA.Draw()   -- vybraný řádek je vidět (posune seznam)
  QA.RowMenu(state.sel, rows[state.sel - state.scroll])
end

SLASH_QUESTADVISOR1 = "/qa"
SLASH_QUESTADVISOR2 = "/questy"
SlashCmdList.QUESTADVISOR = function(msg)
  msg = (msg or ""):lower()
  if msg == "sort" then QuestAdvisor_CycleSort()
  elseif msg == "sipka" or msg == "arrow" then QuestAdvisor_ToggleArrow()
  elseif msg == "zrusit" or msg == "clear" then QuestAdvisor_Clear()
  elseif msg == "tracker" then QuestAdvisor_ToggleBlizzTracker()
  elseif msg == "dungeon" then QuestAdvisor_DungeonMenu()
  elseif msg == "zvuk" then
    DB.dungSound = DB.dungSound == false and true or false
    print(tx("QuestAdvisor: zvuk při splnění úkolu v dungeonu " .. (DB.dungSound == false and "vypnutý" or "zapnutý")))
  elseif msg == "group" then
    DB.group = not DB.group; state.dirty = true
    print(tx("QuestAdvisor: skupinové / dungeon questy " .. (DB.group and "zobrazuji" or "skrývám")))
  else QuestAdvisor_Toggle() end
end

-- ===== automatické questy (4.12., přání uživatele; princip jako OneForAll QoL / Questie – vlastní kód) =====
-- Klikneš na NPC -> quest se sám vezme / odevzdá. Výběr odměny NEpotvrzuje: jen předvybere (nejdřív předmět, který
-- zlepší výbavu podle specu – AH modul AHAdvisor_GearUpgrade, jinak nejdražší u obchodníka) a čeká na tvůj klik.
-- Shift při kliknutí na NPC = nic automaticky. Nevezme: šedé (triviální) a opakovatelné questy z nabídky, sdílené od
-- hráče, s potvrzením (eskorta). Neodevzdá: quest, který chce zlato nebo bitevní známky.
QA.MARKS_ITEMS = { [20558] = true, [20559] = true, [20560] = true }   -- WSG / AB / AV známky
QA.recent = {}   -- [název] = GetTime() automatického odevzdání (ochrana proti smyčce u opakovatelných)
function QA.AutoOn() return DB and DB.autoQuest ~= false end
function QA.Paused() return (IsShiftKeyDown and IsShiftKeyDown()) and true or false end
function QA.JustTurnedIn(title)
  local t = title and QA.recent[title]
  return (t and GetTime and GetTime() - t < 60) and true or false
end
function QA.Repeatable(id)
  return (id and C_QuestLog and C_QuestLog.IsRepeatableQuest and C_QuestLog.IsRepeatableQuest(id)) and true or false
end
function QA.Later(sec, fn)
  if C_Timer and C_Timer.After then C_Timer.After(sec, fn) else fn() end
end

function QA.OnQuestDetail()
  if not QA.AutoOn() or QA.Paused() or not AcceptQuest then return end
  if UnitIsPlayer and UnitExists and UnitExists("npc") and UnitIsPlayer("npc") then return end   -- sdílený od hráče
  if QuestGetAutoAccept and QuestGetAutoAccept() then return end   -- hra ho už vzala sama
  AcceptQuest()
end

function QA.TakesMarks()
  if not (GetNumQuestItems and GetQuestItemLink) then return false end
  for i = 1, GetNumQuestItems() or 0 do
    local link = GetQuestItemLink("required", i)
    local id = type(link) == "string" and tonumber(link:match("item:(%d+)"))
    if id and QA.MARKS_ITEMS[id] then return true end
  end
  return false
end

function QA.OnQuestProgress()
  if not QA.AutoOn() or QA.Paused() or not (IsQuestCompletable and IsQuestCompletable() and CompleteQuest) then return end
  if (GetQuestMoneyToGet and (GetQuestMoneyToGet() or 0) > 0) or QA.TakesMarks() then return end
  CompleteQuest()
end

-- nejlepší odměna na výběr: zlepšení výbavy (největší), jinak nejvyšší výkupní cena × počet; vrací index, důvod
function QA.BestChoice(n)
  local guid = UnitGUID and UnitGUID("player")
  if AHAdvisor_GearScan then pcall(AHAdvisor_GearScan) end
  local bestUp, upI, upTag, bestP, pI, missing = 0.05, nil, nil, -1, nil, false
  local gi = _G.GetItemInfo or (C_Item and C_Item.GetItemInfo)
  for i = 1, n do
    local link = GetQuestItemLink and GetQuestItemLink("choice", i)
    local id = type(link) == "string" and tonumber(link:match("item:(%d+)"))
    if id then
      local ok, up = false, nil
      if AHAdvisor_GearUpgrade and guid then ok, up = pcall(AHAdvisor_GearUpgrade, id, guid, link) end
      if ok and type(up) == "table" and type(up.delta) == "number" and up.delta > bestUp and not up.early then
        bestUp, upI = up.delta, i
        upTag = AHAdvisor_GearTag and AHAdvisor_GearTag(up, true)
      end
      local count = select(3, GetQuestItemInfo("choice", i)) or 1
      local price = gi and select(11, gi(link))
      if type(price) ~= "number" then missing = true
      elseif price * count > bestP then bestP, pI = price * count, i end
    end
  end
  if upI then return upI, "zlepší výbavu " .. (upTag or "") end
  if pI and bestP > 0 then return pI, "nejdražší u obchodníka (" .. (FH.money and FH.money(bestP) or bestP) .. ")", missing end
  return nil, nil, missing
end

-- tlačítko odměny v okně questu (nové UI: RewardButtons, staré: QuestInfoRewardsFrameQuestInfoItemN)
function QA.RewardButton(i)
  local rf = _G.QuestInfoRewardsFrame
  for _, b in ipairs((rf and rf.RewardButtons) or {}) do
    if b.type == "choice" and b.GetID and b:GetID() == i then return b end
  end
  for k = 1, 10 do
    local b = _G["QuestInfoRewardsFrameQuestInfoItem" .. k]
    if b and b.type == "choice" and b.GetID and b:GetID() == i then return b end
  end
end

function QA.Preselect(n, tries)
  if not (QuestFrame and QuestFrame:IsShown()) then return end
  local i, why, missing = QA.BestChoice(n)
  if missing and (tries or 0) < 3 then   -- ceny ještě nejsou načtené -> za chvíli znovu
    QA.Later(0.5, function() QA.Preselect(n, (tries or 0) + 1) end)
    if not i then return end
  end
  if not i then return end
  local b = QA.RewardButton(i)
  if b and QuestInfoItem_OnClick then pcall(QuestInfoItem_OnClick, b)
  elseif QuestInfoFrame then QuestInfoFrame.itemChoice = i end
  local name = GetQuestItemInfo and GetQuestItemInfo("choice", i)
  if QA.preselKey ~= (GetTitleText and GetTitleText() or "") .. i then
    QA.preselKey = (GetTitleText and GetTitleText() or "") .. i
    print(tx("|cff33ff99ForeverHelper|r: předvybráno |cffffd200" .. tostring(name or "?") .. "|r – " .. why
      .. ". Potvrď sám (Dokončit quest)."))
  end
end

function QA.OnQuestComplete()
  if not QA.AutoOn() or QA.Paused() or not GetQuestReward then return end
  local n = GetNumQuestChoices and GetNumQuestChoices() or 0
  local id = GetQuestID and GetQuestID() or 0
  if n > 1 then QA.Preselect(n); return end   -- výběr: jen předvybrat, potvrdí hráč
  local title = GetTitleText and GetTitleText()
  -- počet odměn chvíli po otevření ještě jednou (brzy přečtená 0 by odevzdala quest s výběrem – OneForAll 16.11.)
  QA.Later(0.3, function()
    if QA.Paused() or not (QuestFrame and QuestFrame:IsShown()) then return end
    if (GetTitleText and GetTitleText()) ~= title or (GetQuestID and GetQuestID() or 0) ~= id then return end
    local now = GetNumQuestChoices and GetNumQuestChoices() or 0
    if now > 1 then QA.Preselect(now); return end
    if title and GetTime then QA.recent[title] = GetTime() end
    GetQuestReward(now)
  end)
end

-- NPC s nabídkou: hotový quest odevzdat, jinak vzít nový (ne šedý / opakovatelný)
function QA.OnGossip()
  if not QA.AutoOn() or QA.Paused() or not C_GossipInfo then return end
  for _, q in ipairs((C_GossipInfo.GetActiveQuests and C_GossipInfo.GetActiveQuests()) or {}) do
    if q.isComplete and q.questID and not q.repeatable and (q.frequency or 0) == 0 and not QA.Repeatable(q.questID)
      and not QA.JustTurnedIn(q.title) then C_GossipInfo.SelectActiveQuest(q.questID); return end
  end
  for _, q in ipairs((C_GossipInfo.GetAvailableQuests and C_GossipInfo.GetAvailableQuests()) or {}) do
    if q.questID and not q.repeatable and (q.frequency or 0) == 0 and not q.isTrivial then
      C_GossipInfo.SelectAvailableQuest(q.questID); return
    end
  end
end

function QA.OnGreeting()
  if not QA.AutoOn() or QA.Paused() then return end
  for i = 1, (GetNumActiveQuests and GetNumActiveQuests()) or 0 do
    local title, complete = GetActiveTitle(i)
    local id = GetActiveQuestID and GetActiveQuestID(i)
    if complete and not QA.Repeatable(id) and not QA.JustTurnedIn(title) then SelectActiveQuest(i); return end
  end
  for i = 1, (GetNumAvailableQuests and GetNumAvailableQuests()) or 0 do
    local trivial, rep
    if GetAvailableQuestInfo then
      local t, _, r = GetAvailableQuestInfo(i)
      trivial, rep = t, r
    end
    if not rep and not trivial then SelectAvailableQuest(i); return end
  end
end

function QuestAdvisor_ToggleAuto()
  if not DB then return end
  DB.autoQuest = DB.autoQuest == false and true or false
end

-- ===== značky na nameplatech (4.12.): meč = zabít pro quest, batoh = padá z něj questový předmět, s postupem =====
-- Zdroj 1: data hry v tooltipu jednotky (řádky QuestObjective), zdroj 2: naše data questů (QData: moby úkolu,
-- kill credit, kdo dropuje questový předmět) + postup z quest logu. Hotové úkoly (10/10) nic.
QA.mk = { mobs = {}, pending = false }
function QA.MarksOn() return DB and DB.questMarks ~= false end
local function secret(v) return issecretvalue and issecretvalue(v) or false end

-- [npcID] = { kill = true/false, prog = "3/10" } pro questy v logu
function QA.MarksRebuild()
  local M = {}
  QA.mk.mobs = M
  local D = QA.Data()
  local C = C_QuestLog
  if not (D and C and C.GetNumQuestLogEntries and C.GetInfo and C.GetQuestObjectives) then return end
  for i = 1, C.GetNumQuestLogEntries() or 0 do
    local info = C.GetInfo(i)
    local qid = info and not info.isHeader and info.questID
    local q = qid and D.q[qid]
    if q and q.o then
      local objs = C.GetQuestObjectives(qid) or {}
      local function add(npc, kill, name)
        if M[npc] then return end
        local pick
        for _, o in ipairs(objs) do
          if o.type == (kill and "monster" or "item") and not o.finished then
            if not name or (type(o.text) == "string" and o.text:find(name, 1, true)) then pick = o; break end
            pick = pick or o
          end
        end
        if pick then M[npc] = { kill = kill, prog = (pick.numFulfilled or 0) .. "/" .. (pick.numRequired or 0) } end
      end
      for _, c in ipairs(q.o[1] or {}) do local n = D.n and D.n[c[1]]; add(c[1], true, n and n.n) end
      for _, c in ipairs(q.o[5] or {}) do for _, id in ipairs(c[1] or {}) do add(id, true, nil) end end
      for _, c in ipairs(q.o[3] or {}) do
        local it = D.i and D.i[c[1]]
        for _, id in ipairs((it and it.d) or {}) do add(id, false, it.n) end
      end
    end
  end
end

function QA.NpcID(unit)
  local g = UnitGUID and UnitGUID(unit)
  if type(g) ~= "string" or secret(g) then return nil end
  local kind, id = g:match("^(%a+)%-%d+%-%d+%-%d+%-%d+%-(%d+)")
  if kind == "Creature" then return tonumber(id) end
end

-- úkol u jednotky: kill (true/false), "3/10"
function QA.UnitGoal(unit)
  if C_TooltipInfo and C_TooltipInfo.GetUnit and Enum and Enum.TooltipDataLineType then
    local ok, data = pcall(C_TooltipInfo.GetUnit, unit)
    local want = Enum.TooltipDataLineType.QuestObjective
    if ok and type(data) == "table" and type(data.lines) == "table" and want then
      for _, line in ipairs(data.lines) do
        local t = line.leftText
        if line.type == want and type(t) == "string" and not secret(t) then
          local have, need = t:match("(%d+)%s*/%s*(%d+)")
          have, need = tonumber(have), tonumber(need)
          if have and need and have < need then
            local m = QA.mk.mobs[QA.NpcID(unit) or 0]
            local low = t:lower()
            local kill = (low:find("slain", 1, true) or low:find("killed", 1, true)) and true
              or (m and m.kill) or false
            return kill, have .. "/" .. need
          end
        end
      end
    end
  end
  local m = QA.mk.mobs[QA.NpcID(unit) or 0]
  if m then return m.kill, m.prog end
end

function QA.MarkOf(plate)
  local m = plate and plate.fhQuestMark
  return type(m) == "table" and m or nil
end

function QA.MarkUpdate(unit)
  local plate = C_NamePlate and C_NamePlate.GetNamePlateForUnit and C_NamePlate.GetNamePlateForUnit(unit)
  if not plate then return end
  local kill, prog
  if QA.MarksOn() and not (UnitIsPlayer and UnitIsPlayer(unit)) then kill, prog = QA.UnitGoal(unit) end
  local m = QA.MarkOf(plate)
  if kill == nil then
    if m then m:Hide() end
    return
  end
  if not m then
    m = CreateFrame("Frame", nil, plate)
    m:SetSize(24, 24)
    m.icon = m:CreateTexture(nil, "OVERLAY"); m.icon:SetAllPoints()
    m.text = m:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    m.text:SetPoint("TOP", m, "BOTTOM", 0, 1)
    plate.fhQuestMark = m
  end
  -- vlevo od nameplatu (i s Platerem: plate je rám hry, jeho vzhled je uvnitř)
  m:ClearAllPoints(); m:SetPoint("RIGHT", plate, "LEFT", 2, 0)
  pcall(m.SetFrameLevel, m, ((plate.GetFrameLevel and plate:GetFrameLevel()) or 1) + 30)
  m.icon:SetTexture(kill and "Interface\\Cursor\\Attack" or "Interface\\Icons\\INV_Misc_Bag_08")
  m.text:SetText(prog or "")
  m:Show()
end

function QA.MarksAll()
  if not (C_NamePlate and C_NamePlate.GetNamePlates) then return end
  if QA.MarksOn() then QA.MarksRebuild() end
  for _, plate in ipairs(C_NamePlate.GetNamePlates() or {}) do
    local unit = plate.namePlateUnitToken or (plate.UnitFrame and plate.UnitFrame.unit)
    if unit then QA.MarkUpdate(unit) elseif QA.MarkOf(plate) then QA.MarkOf(plate):Hide() end
  end
end

function QA.MarksSoon()   -- quest log chodí v dávkách
  if QA.mk.pending then return end
  QA.mk.pending = true
  QA.Later(0.3, function() QA.mk.pending = false; QA.MarksAll() end)
end

function QuestAdvisor_ToggleMarks()
  if not DB then return end
  DB.questMarks = DB.questMarks == false and true or false
  QA.MarksAll()
end

QA.autoEv = CreateFrame("Frame")
for _, e in ipairs({ "QUEST_DETAIL", "QUEST_PROGRESS", "QUEST_COMPLETE", "QUEST_GREETING", "GOSSIP_SHOW",
                     "NAME_PLATE_UNIT_ADDED", "NAME_PLATE_UNIT_REMOVED", "QUEST_LOG_UPDATE", "PLAYER_ENTERING_WORLD",
                     "SUPER_TRACKING_CHANGED" }) do
  pcall(QA.autoEv.RegisterEvent, QA.autoEv, e)
end
QA.autoEv:SetScript("OnEvent", function(_, event, unit)
  if not DB then return end
  if event == "QUEST_DETAIL" then QA.OnQuestDetail()
  elseif event == "QUEST_PROGRESS" then QA.OnQuestProgress()
  elseif event == "QUEST_COMPLETE" then QA.OnQuestComplete()
  elseif event == "QUEST_GREETING" then QA.OnGreeting()
  elseif event == "GOSSIP_SHOW" then QA.OnGossip()
  elseif event == "SUPER_TRACKING_CHANGED" then QA.OnSuperTrack()
  elseif event == "NAME_PLATE_UNIT_ADDED" then QA.MarkUpdate(unit)
  elseif event == "NAME_PLATE_UNIT_REMOVED" then
    local plate = C_NamePlate and C_NamePlate.GetNamePlateForUnit and C_NamePlate.GetNamePlateForUnit(unit)
    if QA.MarkOf(plate) then QA.MarkOf(plate):Hide() end
  else QA.MarksSoon() end
end)

-- ===== události =====

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
for _, e in ipairs({ "QUEST_LOG_UPDATE", "QUEST_ACCEPTED", "QUEST_TURNED_IN", "QUEST_REMOVED", "PLAYER_LEVEL_UP",
                     "ZONE_CHANGED_NEW_AREA", "PLAYER_ENTERING_WORLD", "SKILL_LINES_CHANGED" }) do
  ev:RegisterEvent(e)
end
ev:SetScript("OnEvent", function(_, event, arg1)
  -- od 3.12. je Quest modul součástí addonu ForeverHelper (data dál v QuestAdvisorDB)
  if event == "ADDON_LOADED" and (arg1 == "QuestAdvisor" or arg1 == "ForeverHelper") then
    QuestAdvisorDB = QuestAdvisorDB or {}
    DB = QuestAdvisorDB
    QA.DB = DB
    -- Blizzard tracker hned zneviditelnit (průhlednost není chráněná), schová se při přihlášení. 4.12.: i bez
    -- Questie – náš panel questů ho nahrazuje (zapnout jde v ForeverHelper > Questy > Sledování questů hry)
    if not DB.blizzTracker and _G.ObjectiveTrackerFrame then
      pcall(ObjectiveTrackerFrame.SetAlpha, ObjectiveTrackerFrame, 0)
    end
  elseif event == "PLAYER_LOGIN" then
    DB = DB or QuestAdvisorDB or {}
    QuestAdvisorDB, QA.DB = DB, DB
    QA.Done(true)
    build()
    QA.HookMap()
    if not DB.blizzTracker then QA.ApplyBlizzTracker(true) end
  else
    if event == "PLAYER_ENTERING_WORLD" and DB and not DB.blizzTracker then QA.ApplyBlizzTracker(true) end
    -- odevzdaný quest hra do seznamu odevzdaných přidá až za chvíli -> hned sami
    if event == "QUEST_TURNED_IN" then QA.MarkDone(arg1); state.turnedIn = arg1 end
    if event ~= "ZONE_CHANGED_NEW_AREA" then QA.AvailDirty() end
    state.dirty = true
  end
end)
