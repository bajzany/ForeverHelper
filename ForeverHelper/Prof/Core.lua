-- ForeverHelper – modul Profese (od 3.12.2026): velké okno místo herního okna profese (Steam Deck),
-- výroba 1× / N× / vše, hledání a filtry, rada na skill (i recepty od trenéra, které ještě neumíš),
-- plán až na cílový skill s nákupním seznamem a jeho předání do AH modulu (záložka Profese -> KUP).
--
-- Pravidla: nic neběží samo, každé kliknutí = jedna akce (výroba N× je jeden příkaz hry, jako „Create All“
-- v herním okně). Žádná jména postav se neukládají (jen GUID).
--
-- Data receptů, trenérů, poplatků a cen u obchodníků: soubory ofa_*.lua převzaté z addonu OneForAll
-- (GPL-3.0-or-later, Smoergi) skriptem prof/vendor_oneforall.py – plní společnou tabulku addonu (NS).

local _, NS = ...
NS = NS or {}
local DB   -- FHProfDB (SavedVariables)

FHProf = { S = { tab = "recipes", filter = "known", search = "", page = 1, planPage = 1, n = 1, live = {}, sch = {} } }
local F = FHProf
local S = F.S

-- ===== pomocné (společné, Common.lua) =====
local tx, pc = FH.tx, FH.pc
-- 3.12.: klient Forever má jen C_Item.GetItemInfo (stará GetItemInfo chybí -> výkupní cena výrobku byla vždy „?“)
local function GetItemInfo(...)
  local f = _G.GetItemInfo or (C_Item and C_Item.GetItemInfo)
  if f then return f(...) end
end

BINDING_HEADER_FHPROF = "ForeverHelper - Profese"
BINDING_NAME_FHPROF_TOGGLE = tx("Okno profesí: otevřít / zavřít")
BINDING_NAME_FHPROF_NEXT = tx("Profese: další recept (dolů)")
BINDING_NAME_FHPROF_PREV = tx("Profese: předchozí recept (nahoru)")
BINDING_NAME_FHPROF_CRAFT = tx("Profese: vyrobit vybraný recept (Kolikrát×)")

local function P(msg) DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99ForeverHelper|r: " .. tx(msg)) end

local function money(c) return c and FH.money(c) or "?" end

local DIFF = {   -- obtížnost = šance na +1 skill
  [-1] = { "ff3030", "zatím neumíš" }, [0] = { "ff8040", "jistě +1" }, [1] = { "ffff00", "často +1" },
  [2] = { "40c040", "občas +1" }, [3] = { "808080", "už nic" },
}
F.DIFF = DIFF
local DIFF_NAME = { optimal = 0, medium = 1, easy = 2, trivial = 3 }

local function me() return pc(UnitGUID, "player") or "?" end

-- ===== data receptů (OneForAll) =====
function FHProf_Recipes(prof)
  return (NS.PROFESSION_RECIPES and NS.PROFESSION_RECIPES[prof]) or {}
end

-- [spell] = recept z dat; [itemID] = jméno (z materiálů receptů, ať je jméno i bez cache hry)
function FHProf_Index(prof)
  S.idx = S.idx or {}
  if S.idx[prof] then return S.idx[prof] end
  local by = {}
  S.names = S.names or {}
  for _, r in ipairs(FHProf_Recipes(prof)) do
    by[r.s] = r
    if r.i then S.names[r.i] = S.names[r.i] or r.n end
    for _, g in ipairs(r.r or {}) do if g[3] then S.names[g[1]] = S.names[g[1]] or g[3] end end
  end
  S.idx[prof] = by
  return by
end

function FHProf_ItemName(id)
  if not id then return "?" end
  local n = C_Item and pc(C_Item.GetItemNameByID, id)
  if type(n) ~= "string" or n == "" then n = pc(GetItemInfo, id) end
  if type(n) == "string" and n ~= "" then return n end
  if S.names and S.names[id] then return S.names[id] end
  if C_Item then pc(C_Item.RequestLoadItemDataByID, id) end
  return "item " .. id
end

-- jak se recept naučit: "known" | "start" | "trainer" (poplatek, od skillu) | "vendor" (recept u obchodníka) | nil
function FHProf_Source(prof, r, known)
  if known and known[r.s] then return "known", 0 end
  if r.start then return "start", 0 end
  local fees = NS.PROFESSION_FEES and NS.PROFESSION_FEES[prof]
  local fee = fees and fees.fees and fees.fees[r.s]
  if fee then
    -- 3. hodnota = specializace (Armorsmith, Gnomish…): jen když ji postava má, jinak se recept naučit nedá
    if fee[3] and not pc(IsPlayerSpell, fee[3]) then return nil end
    return "trainer", fee[1], fee[2]
  end
  if not r.ri and not r.fav and r.req then return "trainer", nil, r.req end   -- trenér, cena neznámá
  local vp = r.ri and NS.VENDOR_PRICES and NS.VENDOR_PRICES[r.ri]
  if vp and not (NS.RECIPE_REP and NS.RECIPE_REP[r.ri]) and not (NS.RECIPE_SPEC and NS.RECIPE_SPEC[r.ri]) then
    return "vendor", vp, r.req
  end
  return nil
end
local SRC_TEXT = { known = "umíš", start = "umíš", trainer = "trenér", vendor = "recept u obchodníka",
                   favor = "recept za Merchant's Favor" }
F.SRC_TEXT = SRC_TEXT

-- šance na +1 skill při skillu k (klasický vzorec: oranžová jistě, pak (šedá − k) / (šedá − žlutá))
function FHProf_Chance(r, k)
  if not (r.y and r.gr) then
    local d = r.diff
    return (d == 0 and 1) or (d == 1 and 0.75) or (d == 2 and 0.25) or 0
  end
  if k < r.y then return 1 end
  if k >= r.gr then return 0 end
  return (r.gr - k) / math.max(1, r.gr - r.y)
end

function FHProf_DiffAt(r, k)
  if r.req and k < r.req then return -1 end
  if not (r.y and r.g and r.gr) then return r.diff or 3 end
  if k < r.y then return 0 elseif k < r.g then return 1 elseif k < r.gr then return 2 end
  return 3
end

-- ===== ceny =====
-- odkud cena v nákupním seznamu (3.12.: „obchod / trh“ nebylo srozumitelné)
local SRC_PRICE = { obchod = "u obchodníka", aukce = "aukce teď", trh = "aukce obvykle" }

-- materiál za kus: přesně od obchodníka (viděno / data hry), živá aukce (AH modul), obvyklá cena z PC (Data.lua)
function FHProf_Unit(id)
  local adb = AHAdvisorDB
  local seen = adb and adb.vendor and adb.vendor[id]
  if seen and seen.p then return seen.p, "obchod" end
  -- ceny od obchodníků z OneForAll jen u běžného zboží: byliny / součástky má jen pár obchodníků s malou
  -- zásobou, kupují se na aukci (FH.VendorCommon, 3.12.)
  local vp = NS.VENDOR_PRICES and NS.VENDOR_PRICES[id]
  -- 3.12.: u obchodníka z databáze jsi byl a nemá to -> aukce (AHAdvisor_VendorRefuted)
  local refuted = AHAdvisor_VendorRefuted and pc(AHAdvisor_VendorRefuted, id)
  if vp and not refuted and FH.VendorCommon(id) ~= false then return vp, "obchod" end
  if AHAdvisor_ProfMatUnit then
    local u, src = pc(AHAdvisor_ProfMatUnit, id)
    if u then return u, (src == "vendor") and "obchod" or "aukce" end
  end
  local D = AHAdvisorData
  local mk = D and D.mk and D.mk[id]
  if mk and mk[1] and mk[1] > 0 then return mk[1], "trh" end
  local it = D and ((D.items and D.items[id]) or (D.sell and D.sell[id]))
  if it and (it.sellTarget or 0) > 0 then return it.sellTarget, "trh" end
  return nil
end

-- výrobek: kolik dá obchodník (11. hodnota GetItemInfo) a obvyklá cena na aukci po poplatku
function FHProf_Value(id)
  if not id then return nil end
  local v = select(11, pc(GetItemInfo, id))
  local D = AHAdvisorData
  local cut = (D and D.cut) or 0.05
  local mk = D and D.mk and D.mk[id]
  local it = D and ((D.items and D.items[id]) or (D.sell and D.sell[id]))
  local ah = (mk and mk[1]) or (it and (it.sellTarget or 0) > 0 and it.sellTarget) or nil
  return (type(v) == "number" and v > 0) and v or nil, ah and math.floor(ah * (1 - cut)) or nil
end

function FHProf_Count(id, bank)
  local n = pc(GetItemCount, id, bank and true or false)
  if type(n) ~= "number" and C_Item then n = pc(C_Item.GetItemCount, id, bank and true or false) end
  return type(n) == "number" and n or 0
end

-- ===== okno profese hry: čtení =====
local function T() return type(C_TradeSkillUI) == "table" and C_TradeSkillUI or nil end

function FHProf_Ready()
  local t = T()
  return t and pc(t.IsTradeSkillReady) and true or false
end

-- přečte otevřenou profesi (jméno, skill, recepty) do S.live a uloží naučené recepty postavy do DB
function FHProf_Scan()
  local t = T()
  if not t or not FHProf_Ready() then return false end   -- seznam ještě není hotový -> počkat (S.waiting)
  -- cizí profese (odkaz v chatu, guilda) nebo výroba u NPC: nečíst, nepřepsat tím vlastní data
  if pc(t.IsTradeSkillLinked) or pc(t.IsTradeSkillGuild) or pc(t.IsNPCCrafting) then return false end
  local info = pc(t.GetBaseProfessionInfo)
  local name = type(info) == "table" and info.professionName
  if not name or name == "" then return false end
  local ids = pc(t.GetAllRecipeIDs) or {}
  if #ids == 0 then return false end
  S.rank, S.max = info.skillLevel or 0, info.maxSkillLevel or 0
  S.live = {}
  if S.liveProf ~= name then S.sch = {} end   -- schémata receptů platí dál (po výrobě se nemění)
  FHProf_Dirty()
  local known = {}
  for _, rid in ipairs(ids) do
    local ri = pc(t.GetRecipeInfo, rid)
    if type(ri) == "table" then
      local d = ri.relativeDifficulty
      if type(d) == "string" then d = DIFF_NAME[d] end
      S.live[rid] = { name = ri.name, learned = ri.learned and true or false, diff = d,
                      avail = ri.numAvailable or 0, icon = ri.icon }
      if ri.learned then known[rid] = true end
    end
  end
  if DB and type(name) == "string" and name ~= "" then   -- bez jména neukládat (4.12.)
    local g = me()
    local ch = DB.chars[g] or { profs = {} }
    DB.chars[g] = ch
    ch.level = pc(UnitLevel, "player") or ch.level
    ch.profs[name] = { rank = S.rank, max = S.max, known = known, t = date("%Y-%m-%d %H:%M") }
  end
  S.liveProf = name
  return true
end

-- naučené recepty postavy v profesi: živě z okna, jinak uložené (DB), jinak podle jmen z AH modulu
function FHProf_Known(prof)
  if S.liveProf == prof and next(S.live) then
    local k = {}
    for rid, l in pairs(S.live) do if l.learned then k[rid] = true end end
    return k
  end
  local ch = DB and DB.chars[me()]
  local p = ch and ch.profs[prof]
  if p and p.known then return p.known end
  local k = {}
  local adb = AHAdvisorDB
  local ap = adb and adb.prof and adb.prof[me()] and adb.prof[me()].profs and adb.prof[me()].profs[prof]
  if ap then
    local byName = {}
    for _, r in ipairs(FHProf_Recipes(prof)) do byName[r.n] = r.s end
    for _, r in ipairs(ap.recipes or {}) do if r.name and byName[r.name] then k[byName[r.name]] = true end end
  end
  return k
end

-- skill a max profese této postavy (živě / uloženo / AH modul)
function FHProf_Rank(prof)
  if S.liveProf == prof then return S.rank or 0, S.max or 0 end
  local ch = DB and DB.chars[me()]
  local p = ch and ch.profs[prof]
  if p then return p.rank or 0, p.max or 0 end
  local adb = AHAdvisorDB
  local ap = adb and adb.prof and adb.prof[me()] and adb.prof[me()].profs and adb.prof[me()].profs[prof]
  if ap then return ap.rank or 0, ap.max or 0 end
  return 0, 0
end

-- profese postavy pro přepínač (bez okna hry): uložené + z AH modulu, jen ty s daty receptů nebo uložené
function FHProf_MyProfs()
  local out, seen = {}, {}
  -- 4.12.: bez prázdného jména (chybné čtení okna profese -> „Profese: 0 / 0“) a bez plánů / seznamů
  local function add(n)
    if type(n) == "string" and n ~= "" and n ~= "?" and not n:find(" %-> ") and not n:find("^Favor: ")
      and not seen[n] then seen[n] = true; out[#out + 1] = n end
  end
  local ch = DB and DB.chars[me()]
  for n in pairs((ch and ch.profs) or {}) do add(n) end
  local adb = AHAdvisorDB
  local ap = adb and adb.prof and adb.prof[me()]
  for n, p in pairs((ap and ap.profs) or {}) do if not p.plan then add(n) end end
  table.sort(out)
  return out
end

-- ===== jeden recept (data + živé okno) =====
function FHProf_Row(prof, s)
  local r = FHProf_Index(prof)[s]
  local l = S.liveProf == prof and S.live[s] or nil
  local row = { s = s, prof = prof, name = (l and l.name) or (r and r.n) or ("recept " .. s),
                learned = l and l.learned, avail = l and l.avail or nil, icon = l and l.icon, liveDiff = l and l.diff }
  if r then
    row.req, row.y, row.g, row.gr, row.cat, row.ri, row.rn = r.req, r.y, r.g, r.gr, r.cat, r.ri, r.rn
    row.rv = r.src and r.src.v   -- obchodníci s receptem { npc, jméno, zóna, mapa, x, y, fac = "A"/"H" }
    row.out, row.outN = r.i, r.c or 1
    row.reag = {}
    for _, g in ipairs(r.r or {}) do row.reag[#row.reag + 1] = { id = g[1], q = g[2] } end
  end
  -- živé okno má přednost (výrobek, množství, materiály) – hra ví nejlíp
  if l and T() then
    local sch = S.sch[s]
    if sch == nil then
      sch = pc(T().GetRecipeSchematic, s, false) or false
      S.sch[s] = sch
    end
    if sch then
      row.out = sch.outputItemID or row.out
      row.outN = ((sch.quantityMin or row.outN or 1) + (sch.quantityMax or sch.quantityMin or row.outN or 1)) / 2
      local reag = {}
      for _, slot in ipairs(sch.reagentSlotSchematics or {}) do
        local rg = slot.reagents and slot.reagents[1]
        if rg and rg.itemID then reag[#reag + 1] = { id = rg.itemID, q = slot.quantityRequired or 1 } end
      end
      if #reag > 0 then row.reag = reag end
    end
  end
  row.reag = row.reag or {}
  return row
end

-- materiály na n× (bag / chybí / cena), náklady, hodnota výrobku, zisk
function FHProf_Calc(row, n)
  n = n or 1
  local cost, known, mats, can = 0, true, {}, nil
  for _, g in ipairs(row.reag) do
    local unit, src = FHProf_Unit(g.id)
    local have = FHProf_Count(g.id)
    local need = g.q * n
    mats[#mats + 1] = { id = g.id, q = g.q, need = need, have = have, miss = math.max(0, need - have), unit = unit, src = src }
    if unit then cost = cost + unit * g.q else known = false end
    can = math.min(can or math.huge, math.floor(have / math.max(1, g.q)))
  end
  local vend, ah = FHProf_Value(row.out)
  local outN = row.outN or 1
  local best = math.max(vend or 0, ah or 0)
  local value = best > 0 and best * outN or nil
  return { mats = mats, cost = known and cost or nil, value = value, vend = vend, ah = ah,
           profit = (known and value) and (value - cost) or nil,
           can = ((row.avail or 0) > 0 and row.avail) or ((can and can ~= math.huge) and can) or 0 }
end

-- ===== seznam receptů (filtr, hledání, řazení) =====
-- 4.12.: "gear" = Můj boost – od každého slotu nejlepší, co umíš nebo se na svém skillu naučíš (i za Favor),
-- jen když vylepší to, co nosíš, a obléct to jde na tvém levelu (hodnocení výbavy z AH modulu, spec z Nastavení)
local FILTERS = { "known", "skill", "have", "learn", "gear" }
local FILTER_TEXT = { known = "Umím", skill = "Dá skill", have = "Mám suroviny", learn = "Neumím (naučit)", gear = "Můj boost" }
F.FILTERS, F.FILTER_TEXT = FILTERS, FILTER_TEXT

-- seznam se staví znovu jen při změně profese / filtru / hledání / dat (sken, bagy) – S.ver
-- (review 3.12.: dřív při každém překreslení a klávese 400–500 receptů znovu)
function FHProf_Dirty() S.ver = (S.ver or 0) + 1 end
function FHProf_List()
  local prof = S.prof
  if not prof then return {} end
  local gk = ""
  if S.filter == "gear" and AHAdvisor_GearSpecOf then
    -- nová výbava / level / spec -> přepočítat
    gk = tostring(AHAdvisor_GearGen) .. ":" .. tostring(AHAdvisor_GearSpecOf(me()))
  end
  local key = table.concat({ prof, S.filter, S.search or "", S.ver or 0, S.liveProf or "", gk }, "|")
  if S.list and S.listKey == key then return S.list end
  local out = FHProf_BuildList(prof)
  S.list, S.listKey = out, key
  return out
end

function FHProf_BuildList(prof)
  local rank = FHProf_Rank(prof)
  local known = FHProf_Known(prof)
  local spells, seen = {}, {}
  local function add(s) if not seen[s] then seen[s] = true; spells[#spells + 1] = s end end
  if S.liveProf == prof then for s in pairs(S.live) do add(s) end end
  for _, r in ipairs(FHProf_Recipes(prof)) do add(r.s) end
  local q = (S.search or ""):lower()
  local out = {}
  local gear = S.filter == "gear"
  local gd = gear and AHAdvisor_GearUpgrade and AHAdvisorDB and AHAdvisorDB.gear and AHAdvisorDB.gear[me()]
  S.gearPending, S.gearNone = nil, gear and not gd or nil
  -- 4.12. diagnostika (prázdný Můj boost na Decku): kolik receptů hodnoceno / čeká / nejde obléct / horší
  S.gearDiag = { n = 0, pend = 0, no = 0, worse = 0, ids = {}, t = date and date("%H:%M:%S") or "" }
  if gear and DB then DB.gearDiag = S.gearDiag end
  for _, s in ipairs(spells) do
    local row = FHProf_Row(prof, s)
    row.learned = row.learned or known[s] or false
    local src, fee, req = FHProf_Source(prof, FHProf_Index(prof)[s] or { s = s }, known)
    if row.learned then src = "known" end
    -- recept za Merchant's Favor (u obchodníka Favor + stříbro; plán na skill se nemění)
    if src ~= "known" and gear and (FHProf_Index(prof)[s] or {}).fav then src = "favor" end
    row.src, row.fee = src, fee
    row.diff = row.learned and (row.liveDiff or FHProf_DiffAt(row, rank)) or FHProf_DiffAt(row, rank)
    local ok = q == "" or row.name:lower():find(q, 1, true)
    local f = S.filter
    if ok then
      if f == "known" then ok = row.learned
      elseif f == "skill" then ok = row.learned and row.diff >= 0 and row.diff <= 2
      elseif f == "have" then ok = row.learned and (row.avail or FHProf_Calc(row).can) > 0
      elseif f == "learn" then ok = not row.learned and src ~= nil and not (row.gr and row.gr <= rank)
      elseif f == "gear" then
        ok = false
        if gd and row.out and (row.learned or (src ~= nil and (row.req or 0) <= rank)) then
          local up = AHAdvisor_GearUpgrade(row.out, me())
          local dg = S.gearDiag
          dg.n = dg.n + 1
          if up == nil then
            S.gearPending = true   -- data itemu se načítají (GET_ITEM_INFO_RECEIVED)
            dg.pend = dg.pend + 1
            if #dg.ids < 15 then
              -- proč „nevím“: tvar slotu / jméno (cache) / statistiky – čte se z FHProfDB.gearDiag po /reload
              local inst = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
              local _, _, _, loc = pc(inst, row.out)
              local nm = GetItemInfo(row.out)
              local sf = (C_Item and C_Item.GetItemStats) or GetItemStats
              local st = pc(sf, "item:" .. row.out)
              dg.ids[#dg.ids + 1] = string.format("%s %d loc=%s name=%s stats=%s", row.name, row.out, tostring(loc),
                tostring(nm ~= nil), type(st))
              if C_Item and C_Item.RequestLoadItemDataByID then pc(C_Item.RequestLoadItemDataByID, row.out) end
            end
          elseif up == false or up.cant then dg.no = dg.no + 1
          elseif up and not up.cant and not up.same and (up.delta or 0) > 0.05
              and (up.lvl or 0) <= (gd.level or 0) + (AHAdvisor_GEAR_AHEAD or 0) then
            row.up, ok = up, true
          else
            dg.worse = dg.worse + 1
          end
        end
      end
    end
    if ok then out[#out + 1] = row end
  end
  if gear then
    -- od každého slotu jen nejlepší (prsteny / šperky pod jedním jménem slotu), největší boost nahoře
    local best = {}
    for _, row in ipairs(out) do
      local k = (AHAdvisor_GEAR_SLOTNAME and AHAdvisor_GEAR_SLOTNAME[row.up.slot]) or tostring(row.up.slot)
      if not best[k] or row.up.delta > best[k].up.delta then best[k] = row end
    end
    out = {}
    for _, row in pairs(best) do out[#out + 1] = row end
    table.sort(out, function(a, b)
      if a.up.pct ~= b.up.pct then return a.up.pct > b.up.pct end
      return a.name < b.name
    end)
    return out
  end
  table.sort(out, function(a, b)
    local da, db = a.diff < 0 and 9 or a.diff, b.diff < 0 and 9 or b.diff
    if S.filter == "learn" then da, db = 0, 0 end
    if da ~= db then return da < db end
    local ra, rb = a.req or 0, b.req or 0
    if ra ~= rb then
      if S.filter == "learn" then return ra < rb end
      return ra > rb
    end
    return a.name < b.name
  end)
  return out
end

-- ===== plán na cílový skill =====
-- Pro každý bod skillu od `from` do `to` vybere recept s nejnižší očekávanou cenou za bod:
-- (materiál − co za výrobek dá obchodník) / šance na +1, plus poplatek za naučení (rozpočtený).
-- Bere jen recepty, které umíš nebo se dají koupit u trenéra / obchodníka; hodnosti (Journeyman…) přidá,
-- když skill dojde na strop. Vrací kroky (stejný recept za sebou = jeden krok) a nákupní seznam.
function FHProf_Plan(prof, from, to)
  local known = FHProf_Known(prof)
  local rank, cap = FHProf_Rank(prof)
  from = from or rank
  if not cap or cap <= 0 then cap = 75 end
  local level = pc(UnitLevel, "player") or 60
  local fees = NS.PROFESSION_FEES and NS.PROFESSION_FEES[prof]
  -- fees = rankFees (hodnosti) + learnFees (recepty)
  local plan = { prof = prof, from = from, to = to, steps = {}, warn = {}, learn = {}, ranks = {}, fees = 0,
                 rankFees = 0, learnFees = 0 }
  -- kandidáti: cena za výrobu (jednou)
  local cands = {}
  for _, r in ipairs(FHProf_Recipes(prof)) do
    local src, fee, req = FHProf_Source(prof, r, known)
    if src and not (NS.CRAFT_COOLDOWN and NS.CRAFT_COOLDOWN[r.s]) and r.y and r.gr and r.gr > from then
      local row = FHProf_Row(prof, r.s)
      local cost, okc = 0, true
      for _, g in ipairs(row.reag) do
        local u = FHProf_Unit(g.id)
        if u then cost = cost + u * g.q else okc = false end
      end
      local vend = FHProf_Value(row.out)
      -- čistá cena výroby: materiál − co dá obchodník za výrobek, ale aspoň čtvrtina materiálu a 1c (výrobek se
      -- neprodá vždycky; s nulou by recept se šancí 2 % vyšel stejně levně jako jistý – review 3.12.)
      local net = okc and math.max(cost - (vend or 0) * (row.outN or 1), cost * 0.25, 1) or nil
      -- poplatek trenéra neznámý -> odhad podle skillu (klasické ceny ~ 0,2 × skill²), ať nevyhrává „zadarmo“
      local estFee = (src == "trainer" and fee == nil) and math.floor(0.2 * (req or r.req or 1) ^ 2) or nil
      cands[#cands + 1] = { r = r, row = row, src = src, fee = fee or estFee or 0, feeKnown = estFee == nil,
                            req = req or r.req or 0, cost = okc and cost or nil, net = net,
                            vendBack = (vend or 0) * (row.outN or 1) }
    end
  end
  -- 3.12.: materiál, který už máš (bagy, banka, pošta, jiné postavy), je pro plán levnější – nemusíš ho kupovat.
  -- Dřív plán počítal všechno za tržní cenu, po malém pohybu cen přeskočil na jiný recept a nakoupený
  -- materiál zůstal ležet („dělal jsem podle plánu a nevyšlo to“). Zásoba se během plánu postupně spotřebovává.
  local OWN = 0.3   -- vlastní kus = 30 % ceny (pořád má nějakou hodnotu – šel by prodat)
  local stock = {}
  local function stockOf(id)
    if stock[id] == nil then
      local n = FHProf_Count(id, true) or 0
      if AHAdvisor_Transit then n = n + (pc(AHAdvisor_Transit, me(), id) or 0) end
      if FHMail and FHMail.AltCount then n = n + (pc(FHMail.AltCount, id) or 0) end
      stock[id] = n
    end
    return stock[id]
  end
  -- čistá cena jednoho pokusu s ohledem na zásoby (nil = cena materiálu neznámá)
  local function netNow(c)
    if not c.cost then return nil end
    local cost = 0
    for _, g in ipairs(c.row.reag) do
      local u = FHProf_Unit(g.id) or 0
      local own = math.min(g.q, math.max(0, stockOf(g.id)))
      cost = cost + u * (own * OWN + (g.q - own))
    end
    return math.max(cost - c.vendBack, cost * 0.25, 1)
  end
  local learned = {}
  local cur, k = nil, from
  while k < to do
    if k >= cap then
      -- další hodnost u trenéra
      local nr
      for _, rk in ipairs((fees and fees.ranks) or {}) do if rk[3] > cap then nr = rk; break end end
      if not nr then plan.warn[#plan.warn + 1] = "dál to nejde (max " .. cap .. ")"; break end
      if level < (nr[6] or 0) then
        plan.warn[#plan.warn + 1] = string.format("%s chce level %d (máš %d) – plán končí na %d", nr[1], nr[6], level, k)
        break
      end
      -- hodnost z knihy / questu (Cooking, First Aid): ne od trenéra
      plan.ranks[#plan.ranks + 1] = { name = nr[1], cap = nr[3], cost = nr[4], req = nr[5], level = nr[6], at = k,
                                      item = nr.item, quest = nr.quest }
      plan.fees = plan.fees + (nr[4] or 0)
      plan.rankFees = plan.rankFees + (nr[4] or 0)
      cap = nr[3]
      cur = nil
    end
    local best, bestScore
    for _, c in ipairs(cands) do
      if c.req <= k then
        local ch = FHProf_Chance(c.r, k)
        if ch > 0 then
          -- 3.12.: od trenéra se učí všechno (přání hráče) -> recept od trenéra je v ceně, výběr ho neřeší;
          -- platí se jen recept od obchodníka
          local learnCost = (learned[c.r.s] or c.src ~= "vendor") and 0 or c.fee
          -- + 30c za každý pokus = čas (při stejné ceně vyhraje vyšší šance)
          local net = netNow(c)
          local score = net and ((net + 30) / ch + learnCost / 5) or (1e12 + 1 / ch)
          if c == cur then score = score * 0.98 end   -- zbytečně nepřeskakovat mezi stejně drahými
          if not bestScore or score < bestScore then best, bestScore = c, score end
        end
      end
    end
    if not best then
      plan.warn[#plan.warn + 1] = "na skill " .. k .. " nevím o receptu, který by dal skill"
      break
    end
    local ch = FHProf_Chance(best.r, k)
    if best ~= cur then
      plan.steps[#plan.steps + 1] = { c = best, from = k, to = k, exp = 0 }
      cur = best
      if not learned[best.r.s] and best.src ~= "known" and best.src ~= "start" then
        learned[best.r.s] = true
        plan.learn[#plan.learn + 1] = best
        plan.fees = plan.fees + (best.fee or 0)
        plan.learnFees = plan.learnFees + (best.fee or 0)
        if not best.feeKnown then plan.feeGuess = true end
      end
    end
    local st = plan.steps[#plan.steps]
    st.exp = st.exp + 1 / ch
    -- spotřebovat zásobu na tenhle bod (průměrně 1/šance pokusů)
    for _, g in ipairs(best.row.reag) do stock[g.id] = stockOf(g.id) - g.q / ch end
    st.to = k + 1
    k = k + 1
  end
  plan.reached = k
  -- 3.12.: u trenéra se naučí VŠECHNO, na co bude skill (do konce plánu), i recepty, které plán nepoužije.
  -- Jen recepty se známou cenou z tabulky trenéra (ne questy / drop); naučené plánem se nepočítají dvakrát.
  plan.trainAll, plan.trainAllFees = {}, 0
  local fees2 = fees and fees.fees or {}
  for _, r in ipairs(FHProf_Recipes(prof)) do
    local fe = fees2[r.s]
    if fe and not (known and known[r.s]) and not r.start and not learned[r.s] and (fe[2] or r.req or 999) <= plan.reached
       and not (fe[3] and not pc(IsPlayerSpell, fe[3])) then
      plan.trainAll[#plan.trainAll + 1] = { r = r, fee = fe[1] or 0, req = fe[2] or r.req }
      plan.trainAllFees = plan.trainAllFees + (fe[1] or 0)
    end
  end
  table.sort(plan.trainAll, function(a, b) return (a.req or 0) < (b.req or 0) end)
  plan.fees = plan.fees + plan.trainAllFees
  plan.learnFees = plan.learnFees + plan.trainAllFees
  -- nákupní seznam: materiál na všechny výroby (očekávaný počet nahoru), mínus co máš (bagy i banka)
  local need, order, made = {}, {}, {}
  plan.cost, plan.costKnown, plan.vendBack = 0, true, 0
  for _, st in ipairs(plan.steps) do
    st.crafts = math.ceil(st.exp - 1e-9)
    if st.c.cost then plan.cost = plan.cost + st.c.cost * st.crafts else plan.costKnown = false end
    -- co za výrobky dá obchodník (výrobky použité dál v plánu se odečtou níž)
    local v = st.c.row.out and FHProf_Value(st.c.row.out)
    st.vend = v and v * math.floor(st.crafts * (st.c.row.outN or 1)) or 0
    for _, g in ipairs(st.c.row.reag) do
      if not need[g.id] then need[g.id] = 0; order[#order + 1] = g.id end
      need[g.id] = need[g.id] + g.q * st.crafts
    end
    local out = st.c.row.out
    if out then made[out] = (made[out] or 0) + math.floor(st.crafts * (st.c.row.outN or 1)) end
  end
  -- co plán sám vyrobí (např. Cured Light Hide v dřívějším kroku), se nekupuje
  for id, n in pairs(made) do if need[id] then need[id] = math.max(0, need[id] - n) end end
  for _, st in ipairs(plan.steps) do
    if not (st.c.row.out and need[st.c.row.out] ~= nil) then plan.vendBack = plan.vendBack + st.vend end
  end
  -- buyCost = buyAH (aukce) + buyVend (obchodník)
  plan.mats, plan.buyCost, plan.buyKnown, plan.buyAH, plan.buyVend, plan.nAH, plan.nVend = {}, 0, true, 0, 0, 0, 0
  for _, id in ipairs(order) do
    if need[id] > 0 then
      local have = FHProf_Count(id, true)
      local bank = math.max(0, have - FHProf_Count(id, false))
      -- 3.12.: koupené v aukci, co ještě leží v poště (modul AH), se počítá jako „máš“ (ne jako banka)
      if AHAdvisor_Transit then have = have + (pc(AHAdvisor_Transit, pc(UnitGUID, "player"), id) or 0) end
      local unit, src = FHProf_Unit(id)
      -- 3.12.: co leží na jiné mé postavě (modul Pošta si pamatuje bagy a banku), se nekupuje – pošle se poštou
      local alt, altBy = 0, {}
      if FHMail and FHMail.AltCount then alt, altBy = FHMail.AltCount(id) end
      local fromAlt = math.min(alt, math.max(0, need[id] - have))
      local buy = math.max(0, need[id] - have - fromAlt)
      plan.mats[#plan.mats + 1] = { id = id, need = need[id], have = have, bank = bank, buy = buy, unit = unit, src = src,
                                    alt = fromAlt, altBy = altBy }
      if buy > 0 then
        if unit then plan.buyCost = plan.buyCost + unit * buy else plan.buyKnown = false end
        if src == "obchod" then
          plan.buyVend, plan.nVend = plan.buyVend + (unit or 0) * buy, plan.nVend + 1
        else
          plan.buyAH, plan.nAH = plan.buyAH + (unit or 0) * buy, plan.nAH + 1
        end
      end
    end
  end
  table.sort(plan.mats, function(a, b)
    if (a.buy > 0) ~= (b.buy > 0) then return a.buy > 0 end
    return (a.unit or 0) * a.buy > (b.unit or 0) * b.buy
  end)
  return plan
end

-- hotovost na plán u téhle postavy: učení receptů + hodnost + suroviny od obchodníka (aukci může koupit jiná postava)
function FHProf_PlanCash(plan)
  return (plan.fees or 0) + (plan.buyVend or 0)
end

-- uložit pro modul Pošta (FHMailDB.chars[GUID].cash[profese]): jiná postava pak u schránky vidí, kolik poslat
function FHProf_SaveCash(prof, cash)
  local c = FHMailDB and FHMailDB.chars and FHMailDB.chars[me()]
  if not (c and prof) then return end
  c.cash = c.cash or {}
  c.cash[prof] = cash > 0 and cash or nil
  c.money = pc(GetMoney) or c.money
end

-- výchozí cíl: když jsi blízko stropu, další hodnost (62/75 -> 150), jinak strop
function FHProf_DefaultTarget(prof)
  local rank, cap = FHProf_Rank(prof)
  if not cap or cap <= 0 then cap = 75 end
  if rank >= cap - 25 then return math.min(300, cap + 75) end
  return cap
end

function FHProf_Target(prof)
  DB.target = DB.target or {}
  local t = DB.target[prof]
  local rank = FHProf_Rank(prof)
  if not t or t <= rank then t = FHProf_DefaultTarget(prof) end
  return math.min(300, math.max(rank + 1, t))
end

-- ===== trenéři =====
function FHProf_Trainers(prof, rankBit)
  local list = NS.PROFESSION_TRAINERS and NS.PROFESSION_TRAINERS[prof] or {}
  local fees = NS.PROFESSION_FEES and NS.PROFESSION_FEES[prof]
  local fac = pc(UnitFactionGroup, "player")
  local f = fac == "Horde" and "H" or (fac == "Alliance" and "A" or nil)
  local map = C_Map and pc(C_Map.GetBestMapForUnit, "player")
  -- vzdálenost ve světě (stejný kontinent), když to klient umí; jinak stejná zóna první, pak podle abecedy
  local function world(m, x, y)
    if not (C_Map and C_Map.GetWorldPosFromMapPos and CreateVector2D and m) then return nil end
    local cont, pos = pc(C_Map.GetWorldPosFromMapPos, m, CreateVector2D(x, y))
    if cont and type(pos) == "table" and pos.GetXY then return cont, pos:GetXY() end
  end
  local pcont, px, py
  local ppos = map and C_Map and pc(C_Map.GetPlayerMapPosition, map, "player")
  if type(ppos) == "table" and ppos.GetXY then pcont, px, py = world(map, ppos:GetXY()) end
  local out = {}
  for _, t in ipairs(list) do
    local okf = not f or (t[4] or ""):find(f, 1, true)
    local teaches = not rankBit or not (fees and fees.trainers) or ((fees.trainers[t[1]] or 0) % (rankBit * 2) >= rankBit)
    if okf and teaches then
      local d = (t[5] == map) and 0 or 1e9
      if pcont then
        local c, x, y = world(t[5], (t[6] or 0) / 100, (t[7] or 0) / 100)
        if c == pcont and x then d = math.sqrt((x - px) ^ 2 + (y - py) ^ 2) else d = 1e9 end
      end
      out[#out + 1] = { t = t, d = d }
    end
  end
  table.sort(out, function(a, b)
    if a.d ~= b.d then return a.d < b.d end
    return (a.t[8] or "") < (b.t[8] or "")
  end)
  for i, e in ipairs(out) do out[i] = e.t end
  return out
end

-- 3.12.: kde koupit recept („trenér mě to neučí“): obchodníci z dat receptu pro tvou frakci, nejbližší první.
-- Vrací seznam ve tvaru trenéra { npc, jméno, nil, frakce, mapa, x, y, zóna } (FHProf_TrainerWaypoint)
function FHProf_RecipeVendors(row)
  local fac = pc(UnitFactionGroup, "player")
  local f = fac == "Horde" and "H" or (fac == "Alliance" and "A" or nil)
  local map = C_Map and pc(C_Map.GetBestMapForUnit, "player")
  local out = {}
  for _, v in ipairs((row and row.rv) or {}) do
    if not (f and v.fac and v.fac ~= f) then
      out[#out + 1] = { v[1], v[2], nil, v.fac, v[4], v[5], v[6], v[3] }
    end
  end
  return FHProf_SortByDistance(out)
end

-- 3.12.: seřadit místa (tvar trenéra: [5] mapa, [6] x, [7] y v %) od nejbližšího; t.dist = yardy (stejný kontinent),
-- nil = jiný kontinent / klient vzdálenost neumí (pak stejná mapa první, dál podle zóny)
function FHProf_SortByDistance(list)
  local map = C_Map and pc(C_Map.GetBestMapForUnit, "player")
  local function world(m, x, y)
    if not (C_Map and C_Map.GetWorldPosFromMapPos and CreateVector2D and m) then return nil end
    local cont, pos = pc(C_Map.GetWorldPosFromMapPos, m, CreateVector2D(x, y))
    if cont and type(pos) == "table" and pos.GetXY then return cont, pos:GetXY() end
  end
  local pcont, px, py
  local ppos = map and C_Map and pc(C_Map.GetPlayerMapPosition, map, "player")
  if type(ppos) == "table" and ppos.GetXY then pcont, px, py = world(map, ppos:GetXY()) end
  for _, t in ipairs(list) do
    t.dist = nil
    if pcont then
      local c, x, y = world(t[5], (t[6] or 0) / 100, (t[7] or 0) / 100)
      if c == pcont and x then t.dist = math.sqrt((x - px) ^ 2 + (y - py) ^ 2) end
    end
  end
  table.sort(list, function(a, b)
    if (a.dist ~= nil) ~= (b.dist ~= nil) then return a.dist ~= nil end
    if a.dist and b.dist and a.dist ~= b.dist then return a.dist < b.dist end
    local am, bm = a[5] == map, b[5] == map
    if am ~= bm then return am end
    return (a[8] or "") < (b[8] or "")
  end)
  return list
end

-- všechna místa, kde recept získat: obchodníci s receptem, nebo trenéři (recept od trenéra), nejbližší první.
-- Vrací seznam míst + co to je („obchodník s receptem“ / „trenér“); prázdný = drop / quest (nevíme kde)
function FHProf_Places(row)
  if not row or row.learned then return {}, nil end
  local src = row.src
  if not src then
    local r = FHProf_Index(row.prof)[row.s]
    src = r and FHProf_Source(row.prof, r)
  end
  if src == "vendor" then return FHProf_RecipeVendors(row), "obchodník s receptem" end
  if src == "trainer" then
    local out = {}
    for _, t in ipairs(FHProf_Trainers(row.prof)) do out[#out + 1] = t end
    return FHProf_SortByDistance(out), "trenér"
  end
  return {}, nil
end

-- kde koupit materiál: obchodník (zjištěný / z databáze), jinak aukce
function FHProf_MatWhere(id, src)
  if src == "obchod" then
    local adb = AHAdvisorDB
    local seen = adb and adb.vendor and adb.vendor[id]
    if seen and seen.npc then return "obchodník " .. seen.npc .. " (viděl jsi u něj)" end
    local w = AHAdvisor_VendorWhere and pc(AHAdvisor_VendorWhere, id)
    return w and ("obchodník " .. w .. " (podle databáze – když ho nemá, addon si to zapamatuje)")
      or "obchodník (běžné zboží – obchodníci se surovinami pro profese)"
  end
  return "aukce (záložka Profese v aukci, tlačítko KUP)"
end

-- 3.12.: naše okno zavřít a otevřít mapu světa na mapě trenéra (bod je na ní vidět)
function FHProf_OpenMap(mapID)
  if F.frame and F.frame:IsShown() then FHProf_Show(false) end
  if type(OpenWorldMap) == "function" and pcall(OpenWorldMap, mapID) then return true end
  local wm = _G.WorldMapFrame
  if wm and not (wm.IsShown and wm:IsShown()) then
    if ToggleWorldMap then pc(ToggleWorldMap) elseif ShowUIPanel then pc(ShowUIPanel, wm) end
  end
  if wm and wm.SetMapID and mapID then pcall(wm.SetMapID, wm, mapID) end
  return wm ~= nil
end

-- trenér na mapu (bod na mapě hry, když to klient umí) + otevřít mapu
function FHProf_TrainerWaypoint(t, who)
  if not t then return false end
  who = who or "trenér"
  local okWP = false
  if not (C_Map and C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates) then
    P(string.format("%s %s: %s %.1f, %.1f (bod na mapě tady nejde nastavit)", who, t[2], t[8] or "?", t[6], t[7]))
  elseif C_Map.CanSetUserWaypointOnMap and pc(C_Map.CanSetUserWaypointOnMap, t[5]) == false then
    P(string.format("%s %s (%s %.1f, %.1f) – na tuhle mapu bod nejde", who, t[2], t[8] or "?", t[6], t[7]))
  else
    local pt = pc(UiMapPoint.CreateFromCoordinates, t[5], t[6] / 100, t[7] / 100)
    if pt and pcall(C_Map.SetUserWaypoint, pt) then
      if C_SuperTrack then pc(C_SuperTrack.SetSuperTrackedUserWaypoint, true) end
      P(string.format("%s %s – bod na mapě (%s %.1f, %.1f)", who, t[2], t[8] or "?", t[6], t[7]))
      okWP = true
    else
      P(string.format("%s %s: %s %.1f, %.1f (bod na mapě se nepovedl)", who, t[2], t[8] or "?", t[6], t[7]))
    end
  end
  FHProf_OpenMap(t[5])
  return okWP
end

-- ===== nákup na aukci: plán -> AH modul (záložka Profese, tlačítko KUP) =====
-- Do AHAdvisorDB.prof[postava].profs se zapíše „profese -> cíl (plán)“ s jedním řádkem: všechny suroviny
-- plánu v celkovém množství (AH modul počítá, co chybí v bagu, a KUP kupuje po jednom materiálu).
function FHProf_PlanKey(prof) return prof .. " -> plan" end

function FHProf_SendToAH(plan)
  if not AHAdvisorDB then P("AH modul není načtený"); return false end
  if not plan or #plan.mats == 0 then P("plán nemá žádné suroviny"); return false end
  local adb = AHAdvisorDB
  adb.prof = adb.prof or {}
  local g = me()
  local ch = adb.prof[g] or { profs = {} }
  adb.prof[g] = ch
  ch.profs = ch.profs or {}
  local _, cls = pc(UnitClass, "player")
  ch.class, ch.level = ch.class or cls, ch.level or pc(UnitLevel, "player")
  local reag = {}
  -- celkem minus co je v bance (aukce počítá jen bagy – jinak by kupovala znovu, co máš v bance);
  -- own = kolik má tahle postava v bagu teď (3.12.: nakupuje-li jiná postava, odečte se tohle + její bag)
  for _, m in ipairs(plan.mats) do
    local q = m.need - (m.bank or 0)
    if q > 0 then reag[#reag + 1] = { id = m.id, q = q, own = math.max(0, (m.have or 0) - (m.bank or 0)) } end
  end
  if #reag == 0 then P("všechno na plán už máš (bagy + banka)"); return false end
  local rank, max = FHProf_Rank(plan.prof)
  ch.profs[FHProf_PlanKey(plan.prof)] = { rank = rank, max = max, plan = true, n = 1, t = date("%Y-%m-%d %H:%M"),
    api = {}, recipes = { { name = string.format("Nakup na skill %d (%s)", plan.reached, plan.prof), diff = 0,
                            fixed = true, reag = reag } } }
  P(string.format("nákup na %s %d poslán do aukce: záložka Profese -> %s (%d surovin)",
    plan.prof, plan.reached, FHProf_PlanKey(plan.prof), #reag))
  return true
end

function FHProf_ClearAH(prof)
  local adb = AHAdvisorDB
  local ch = adb and adb.prof and adb.prof[me()]
  if ch and ch.profs and ch.profs[FHProf_PlanKey(prof)] then
    ch.profs[FHProf_PlanKey(prof)] = nil
    P("nákup pro " .. prof .. " z aukce smazán")
    return true
  end
  return false
end

function FHProf_InAH(prof)
  local adb = AHAdvisorDB
  local ch = adb and adb.prof and adb.prof[me()]
  return ch and ch.profs and ch.profs[FHProf_PlanKey(prof)] ~= nil
end

-- ===== „Chci vyrobit“ (4.12.): vlastní nákupní seznam do aukce =====
-- U receptu (v jakémkoli filtru) tlačítko „Chci vyrobit N×“ (N = Kolikrát) přidá / odebere recept ze seznamu
-- FHProfDB.chars[guid].want[prof][spell] = N. Seznam se hned propíše do AH modulu jako pseudo-profese
-- „<prof> -> výroba“ (záložka Profese v aukci): suroviny sečtené přes všechny recepty, KUP po řadě nebo po jedné.
-- Každá úspěšná výroba odečte 1 kus (vyrobené zmizí ze seznamu samo).
function FHProf_WantKey(prof) return prof .. " -> výroba" end

function FHProf_Want(prof)
  local g = me()
  if not DB then return {} end
  DB.chars = DB.chars or {}
  DB.chars[g] = DB.chars[g] or { profs = {} }
  local ch = DB.chars[g]
  ch.want = ch.want or {}
  ch.want[prof] = ch.want[prof] or {}
  return ch.want[prof]
end

-- seznam -> AH modul (bez seznamu se pseudo-profese smaže)
function FHProf_SyncWant(prof)
  local adb = AHAdvisorDB
  if not (adb and prof) then return end
  adb.prof = adb.prof or {}
  local g = me()
  local ch = adb.prof[g] or { profs = {} }
  adb.prof[g] = ch
  ch.profs = ch.profs or {}
  local want = FHProf_Want(prof)
  local total, order, names = {}, {}, {}
  for s, n in pairs(want) do
    local row = FHProf_Row(prof, s)
    names[#names + 1] = string.format("%s %d×", row.name, n)
    for _, gr in ipairs(row.reag) do
      if not total[gr.id] then order[#order + 1] = gr.id end
      total[gr.id] = (total[gr.id] or 0) + gr.q * n
    end
  end
  if #names == 0 then ch.profs[FHProf_WantKey(prof)] = nil; return end
  table.sort(names)
  local reag = {}
  for _, id in ipairs(order) do
    -- jako plán na skill: co je v bance, se nekupuje (aukce sama odečte bagy)
    local bag, all = FHProf_Count(id, false), FHProf_Count(id, true)
    local q = total[id] - math.max(0, all - bag)
    if q > 0 then reag[#reag + 1] = { id = id, q = q, own = bag } end
  end
  local _, cls = pc(UnitClass, "player")
  ch.class, ch.level = ch.class or cls, ch.level or pc(UnitLevel, "player")
  local rank, max = FHProf_Rank(prof)
  ch.profs[FHProf_WantKey(prof)] = { rank = rank, max = max, plan = true, n = 1, t = date("%Y-%m-%d %H:%M"), api = {},
    recipes = { { name = "Výroba: " .. table.concat(names, ", "), diff = 0, fixed = true, reag = reag } } }
end

-- tlačítko u receptu: přidat N× (Kolikrát) / stejné N znovu = odebrat / jiné N = změnit
function FHProf_ToggleWant(row)
  if not (row and row.prof) then return end
  local want = FHProf_Want(row.prof)
  local n = FHProf_CraftQty(row)
  if want[row.s] == n then
    want[row.s] = nil
    S.msg = row.name .. ": odebráno ze seznamu výroby."
  else
    want[row.s] = n
    S.msg = string.format("%s %d× v seznamu výroby – suroviny koupíš v aukci: Profese -> %s.", row.name, n,
      FHProf_WantKey(row.prof))
  end
  FHProf_SyncWant(row.prof)
  FHProf_Refresh()
end

-- 4.12.: celý seznam výroby pryč (tlačítko „Zrušit seznam“; první klik jen připraví, druhý do 5 s maže)
function FHProf_WantCount(prof)
  local n = 0
  if prof then for _ in pairs(FHProf_Want(prof)) do n = n + 1 end end
  return n
end
function FHProf_ClearWant(prof)
  if not prof or FHProf_WantCount(prof) == 0 then return false end
  local now = (GetTime and GetTime()) or 0
  if not (S.clearArm and S.clearArm.prof == prof and now - S.clearArm.t <= 5) then
    S.clearArm = { prof = prof, t = now }
    S.msg = "Klikni znovu na POTVRDIT – smaže celý seznam výroby (" .. prof .. ")."
    FHProf_Refresh()
    return false
  end
  S.clearArm = nil
  local ch = DB.chars and DB.chars[me()]
  if ch and ch.want then ch.want[prof] = nil end
  FHProf_SyncWant(prof)
  S.msg = "Seznam výroby (" .. prof .. ") smazán – i z aukce."
  FHProf_Refresh()
  return true
end

function FHProf_DrawClear()
  if not F.clearBtn then return end
  local cnt = (F.detailIn ~= "plan") and FHProf_WantCount(S.prof) or 0
  local armed = S.clearArm and S.clearArm.prof == S.prof and ((GetTime and GetTime()) or 0) - S.clearArm.t <= 5
  F.clearBtn:SetText(tx(armed and "|cffffd200POTVRDIT|r smazání" or ("Zrušit seznam (" .. cnt .. ")")))
  F.clearBtn:SetShown(cnt > 0)
end

-- vyrobeno 1× -> o kus méně v seznamu
function FHProf_WantCrafted(spellID)
  -- profese z rozjeté výroby (S.craft), jinak z otevřeného okna; záznam pro kontrolu (Deck 4.12.: Belt
  -- vyrobený, v seznamu zůstal) – posledních 10 v FHProfDB.wantLog
  local prof = (S.craft and S.craft.s == spellID and S.craft.prof) or S.liveProf
  if not (prof and spellID and DB) then return end
  local want = FHProf_Want(prof)
  DB.wantLog = DB.wantLog or {}
  table.insert(DB.wantLog, string.format("%s %s %s had=%s", date("%H:%M:%S"), tostring(spellID), tostring(prof),
    tostring(want[spellID])))
  while #DB.wantLog > 10 do table.remove(DB.wantLog, 1) end
  if not want[spellID] then return end
  want[spellID] = want[spellID] > 1 and want[spellID] - 1 or nil
  FHProf_SyncWant(prof)
end

-- ===== výroba (jen u otevřeného okna profese, jeden klik = jeden příkaz hry) =====
-- 3.12.: proč teď vyrábět nejde (šedá tlačítka bez vysvětlení mátla) – nil = jde
function FHProf_CraftBlock(row)
  if not row then return "Vyber recept." end
  if not (FHProf_Ready() and S.liveProf == row.prof) then return "closed" end
  local l = S.live[row.s]
  if not (l and l.learned) then return "Tenhle recept ještě neumíš – nejdřív se ho nauč." end
  if FHProf_Avail(row) <= 0 then
    return "V bagu nemáš suroviny na 1 kus (banka a pošta se nepočítají – vyndej je do bagu)."
  end
  return nil
end

-- kolik kusů jde vyrobit: hra (numAvailable – čerstvě, ne z doby otevření okna) nebo podle bagu, co je víc
-- (3.12.: hra hlásila 0, i když byl materiál v bagu -> tlačítka šedá). Když to hra opravdu nedovolí, odmítne sama.
function FHProf_Avail(row)
  local l = S.live[row.s]
  local a = (l and l.avail) or 0
  local t = T()
  if t and S.liveProf == row.prof then
    local ri = pc(t.GetRecipeInfo, row.s)
    if type(ri) == "table" and type(ri.numAvailable) == "number" then
      a = ri.numAvailable
      if l then l.avail = a end
    end
  end
  local can
  for _, g in ipairs(row.reag or {}) do
    can = math.min(can or math.huge, math.floor(FHProf_Count(g.id) / math.max(1, g.q or 1)))
  end
  -- hra víc ví (nástroje, reagenty v jiném bagu) -> když hlásí kusy, platí její číslo; 0 = možná zastaralé -> bag
  if a <= 0 and can and can ~= math.huge then a = can end
  return a
end

-- průběh výroby: pruh podle UnitCastingInfo (jen dokud se kouzlí – OnUpdate běží jen u viditelného pruhu)
function FHProf_CastTick()
  local cb = F.cast
  if not cb then return end
  local name, _, _, start, finish = pc(UnitCastingInfo, "player")
  local c = S.craft
  if not (name and start and finish and finish > start) then
    if not (c and c.done < c.total) then cb:Hide() end   -- mezi kusy krátce bez castu: pruh nechat
    return
  end
  local now = (pc(GetTime) or 0) * 1000
  pc(cb.SetValue, cb, math.max(0, math.min(1, (now - start) / (finish - start))))
  cb.text:SetText(tx(c and string.format("Vyrábím %s   %d / %d", c.name, math.min(c.done + 1, c.total), c.total)
    or ("Vyrábím " .. name)))
end

-- 3.12.: deník výroby – vyrobený kus (i z herního okna) do deníku AH modulu s cenou materiálu na 1 výrobek;
-- v Prodeji je pak „vyrob. X“ místo „nasbíráno“ a zisk se počítá z ceny materiálu
function FHProf_LogCraft(spellID)
  if not (spellID and S.liveProf and S.live[spellID] and AHAdvisor_LogCraft) then return end
  local row = FHProf_Row(S.liveProf, spellID)
  if not (row and row.out) then return end
  local c = FHProf_Calc(row, 1)
  local outN = math.max(1, row.outN or 1)
  local unit = c.cost and math.floor(c.cost / outN + 0.5) or nil
  pcall(AHAdvisor_LogCraft, row.out, math.max(1, math.floor(outN + 0.5)), unit)
end

-- události kouzla hráče (výroba = kouzlo s ID receptu)
function FHProf_CastEvent(event, spellID)
  local c, cb = S.craft, F.cast
  if event == "UNIT_SPELLCAST_START" then
    if cb and (c or (S.selRow and spellID == S.selRow.s)) then cb:Show(); FHProf_CastTick() end
  elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
    FHProf_LogCraft(spellID)
    pcall(FHProf_WantCrafted, spellID)
    if c and spellID == c.s then
      c.done = c.done + 1
      if c.done >= c.total then
        S.craft = nil
        S.msg = string.format("Hotovo: %d× %s", c.total, c.name)
        if cb then cb:Hide() end
        FHProf_RefreshSoon()
      end
    end
  elseif event == "UNIT_SPELLCAST_INTERRUPTED" or event == "UNIT_SPELLCAST_FAILED" then
    if c and (not spellID or spellID == c.s) then
      S.msg = string.format("Výroba přerušena: hotovo %d / %d", c.done, c.total)
      S.craft = nil
      if cb then cb:Hide() end
      FHProf_RefreshSoon()
    end
  end
end

-- otevřít okno profese (1 klik = 1 akce); hra pak sama naplní seznam receptů a výroba půjde
function FHProf_OpenTrade(prof)
  local t = T()
  for _, i in pairs({ pc(GetProfessions) }) do
    if type(i) == "number" then
      local name, _, _, _, _, _, line = pc(GetProfessionInfo, i)
      if name == prof and line and t and t.OpenTradeSkill and pcall(t.OpenTradeSkill, line) then
        S.msg = "Otevírám " .. prof .. "…"
        FHProf_Refresh()
        return true
      end
    end
  end
  S.msg = "Otevři profesi ze spellbooku (addon ji otevřít nemůže)."
  FHProf_Refresh()
  return false
end

-- kolik kusů navrhnout: v plánu na skill = počet výrob z prvního kroku s tímhle receptem (×14), jinak Kolikrát
function FHProf_CraftQty(row)
  if S.tab == "plan" and S.planDetail and S.plan and row then
    for _, st in ipairs(S.plan.steps or {}) do
      if st.c.row.s == row.s then return st.crafts, true end
    end
  end
  return FHProf_QTY[S.qi or 3], false
end

function FHProf_Craft(n)
  local row = S.selRow
  if not row then S.msg = "Vyber recept."; FHProf_Refresh(); return false end
  if not (FHProf_Ready() and S.liveProf == row.prof) then
    S.msg = "Vyrábět jde jen s otevřenou profesí (otevři ji ze spellbooku)."; FHProf_Refresh(); return false
  end
  local l = S.live[row.s]
  if not (l and l.learned) then S.msg = "Tenhle recept ještě neumíš."; FHProf_Refresh(); return false end
  local can = FHProf_Avail(row)
  if can <= 0 then S.msg = "Chybí suroviny."; FHProf_Refresh(); return false end
  n = (n == "all") and can or math.min(n or 1, can)
  local ok = pcall(T().CraftRecipe, row.s, n)
  S.msg = ok and string.format("Vyrábím %d× %s", n, row.name) or "Hra výrobu odmítla."
  S.craft = ok and { s = row.s, name = row.name, total = n, done = 0, prof = row.prof } or nil
  FHProf_Refresh()
  return ok, n
end

-- ===== okno =====
local W, H = 1120, 700
local ROW_H, ROWS = 46, 11
local PROWS = 10
local DETAIL_W = 555   -- detail receptu: vejde se vpravo v obou záložkách
-- nákupní seznam v plánu (víc = kolečko myši / další strana); 4.12.: 8 × 34 (cena má 2 řádky – při velkém
-- písmu lezla do dalšího řádku a součty pod seznamem se překrývaly)
local SHOP_ROWS, SHOP_STEP = 8, 34
F.ROWS, F.PROWS = ROWS, PROWS
local QTY = { 1, 3, 5, 10, 20 }
FHProf_QTY = QTY   -- pro FHProf_CraftQty (definovaná výš)

local function btn(parent, label, w, h, onClick, font)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(w, h or 40)
  pcall(b.SetNormalFontObject, b, font or "FHFontNormalLarge")
  pcall(b.SetHighlightFontObject, b, font == "FHFontNormal" and "FHFontHighlight" or "FHFontHighlightLarge")
  b:SetText(tx(label))
  b:SetScript("OnClick", onClick)
  return b
end
local function fs(parent, font, w, justify)
  local f = parent:CreateFontString(nil, "OVERLAY", font or "FHFontHighlight")
  if w then f:SetWidth(w) end
  f:SetJustifyH(justify or "LEFT")
  return f
end
local function setTip(b, idFn)
  b:SetScript("OnEnter", function(self)
    local id = idFn(self)
    if not id then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    pcall(GameTooltip.SetItemByID, GameTooltip, id)
    -- 3.12.: u materiálu i kde ho koupit
    if self.where then pcall(GameTooltip.AddLine, GameTooltip, tx("Kde koupit: " .. self.where), 0.4, 0.8, 1, true) end
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

function FHProf_Build()
  if F.frame then return F.frame end
  local ok, f = pcall(CreateFrame, "Frame", "ForeverHelperProf", UIParent, "BasicFrameTemplateWithInset")
  if not ok or not f then
    f = CreateFrame("Frame", "ForeverHelperProf", UIParent)
    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.07, 0.94)
  end
  F.frame = f
  f:SetSize(W, H)
  f:SetFrameStrata("HIGH")
  f:SetClampedToScreen(true)
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(self) if DB and DB.fit == false then self:StartMoving() end end)
  f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
  if f.HookScript then f:HookScript("OnHide", function() FHProf_OnHide() end) end
  if UISpecialFrames then table.insert(UISpecialFrames, "ForeverHelperProf") end

  F.title = fs(f, "FHFontNormal", W - 60)
  F.title:SetPoint("TOPLEFT", 38, -6)
  if FH.ShotButton then FH.ShotButton(f, 10, -2) end   -- snímek pro Clauda

  -- pruh nahoře: rozcestník (karty), záložky, původní okno, velikost
  F.profBtn = btn(f, "< Profese", 160, 40, function() FHProf_SetTab("hub") end)
  F.profBtn:SetPoint("TOPLEFT", 12, -30)
  F.tabRecipes = btn(f, "Recepty", 170, 40, function() FHProf_SetTab("recipes") end)
  F.tabRecipes:SetPoint("LEFT", F.profBtn, "RIGHT", 18, 0)
  F.tabPlan = btn(f, "Plán na skill", 190, 40, function() FHProf_SetTab("plan") end)
  F.tabPlan:SetPoint("LEFT", F.tabRecipes, "RIGHT", 6, 0)

  -- ---- rozcestník: karty profesí (jako v aukci) ----
  F.cards = FH.CardList(f, W - 24, H - 90, { wheel = true })
  F.cards.box:SetPoint("TOPLEFT", 12, -78)
  F.cards.box:Hide()
  F.origBtn = btn(f, "Původní okno", 180, 40, function() FHProf_Original() end, "FHFontNormal")
  F.origBtn:SetPoint("TOPRIGHT", -150, -30)
  F.fitBtn = btn(f, "Menší okno", 130, 40, function() FHProf_ToggleFit() end, "FHFontNormal")
  F.fitBtn:SetPoint("TOPRIGHT", -14, -30)

  -- ---- záložka Recepty ----
  local rp = CreateFrame("Frame", nil, f)
  rp:SetPoint("TOPLEFT", 0, -76)
  rp:SetPoint("BOTTOMRIGHT", 0, 0)
  F.recipesPane = rp
  local okE, eb = pcall(CreateFrame, "EditBox", "ForeverHelperProfSearch", rp, "InputBoxTemplate")
  if okE and eb then
    eb:SetSize(220, 34)
    eb:SetPoint("TOPLEFT", 22, -4)
    pcall(eb.SetAutoFocus, eb, false)
    pcall(eb.SetFontObject, eb, "FHFontHighlightLarge")
    eb:SetScript("OnTextChanged", function(self)
      S.search = (self:GetText() or ""):lower()
      S.page = 1
      FHProf_Refresh()
    end)
    eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    eb:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    F.search = eb
    local hint = fs(rp, "FHFontDisable")
    hint:SetPoint("LEFT", eb, "LEFT", 6, 0)
    hint:SetText(tx("hledat…"))
    F.searchHint = hint
  end
  F.filterBtn = btn(rp, "Umím", 220, 38, function() FHProf_CycleFilter() end)
  F.filterBtn:SetPoint("TOPLEFT", 252, -2)

  F.rows = {}
  local list = CreateFrame("Frame", nil, rp)
  list:SetPoint("TOPLEFT", 12, -44)
  list:SetSize(480, ROWS * ROW_H)
  pcall(list.EnableMouseWheel, list, true)
  list:SetScript("OnMouseWheel", function(_, d) FHProf_Page(d > 0 and -1 or 1) end)
  for i = 1, ROWS do
    local b = CreateFrame("Button", nil, list)
    b:SetSize(470, ROW_H - 2)
    b:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.10)
    b.sel = b:CreateTexture(nil, "BACKGROUND")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.18)
    b.sel:Hide()
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(ROW_H - 6, ROW_H - 6)
    b.icon:SetPoint("LEFT", 2, 0)
    b.name = fs(b, "FHFontHighlightLarge", 410)
    b.name:SetPoint("TOPLEFT", ROW_H + 2, -4)
    pcall(b.name.SetWordWrap, b.name, false)
    b.sub = fs(b, "FHFontNormalSmall", 410)
    b.sub:SetPoint("BOTTOMLEFT", ROW_H + 2, 5)
    pcall(b.sub.SetWordWrap, b.sub, false)
    b:SetScript("OnClick", function(self) if self.row then FHProf_Select(self.row.s) end end)
    setTip(b, function(self) return self.row and self.row.out end)
    F.rows[i] = b
  end
  F.pageUp = btn(rp, "<", 60, 36, function() FHProf_Page(-1) end)
  F.pageUp:SetPoint("TOPLEFT", 12, -(52 + ROWS * ROW_H))
  F.pageText = fs(rp, "FHFontNormal", 200, "CENTER")
  F.pageText:SetPoint("LEFT", F.pageUp, "RIGHT", 6, 0)
  F.pageDown = btn(rp, ">", 60, 36, function() FHProf_Page(1) end)
  F.pageDown:SetPoint("LEFT", F.pageText, "RIGHT", 6, 0)

  -- detail receptu vpravo: vlastní rámeček, ať jde ukázat i v záložce Plán (FHProf_PlaceDetail, 3.12.)
  local dp = CreateFrame("Frame", nil, rp)
  dp:SetSize(DETAIL_W, H - 76)
  F.detail = dp
  F.dIcon = dp:CreateTexture(nil, "ARTWORK")
  F.dIcon:SetSize(52, 52)
  F.dIcon:SetPoint("TOPLEFT", 0, -4)
  F.dName = fs(dp, "FHFontNormalHuge", DETAIL_W - 60)
  F.dName:SetPoint("TOPLEFT", 60, -6)
  F.dInfo = fs(dp, "FHFontHighlight", DETAIL_W - 60)
  F.dInfo:SetPoint("TOPLEFT", 60, -38)
  -- 3.12.: tooltip výrobku (ikona + název) jako u materiálů
  local dTip = CreateFrame("Button", nil, dp)
  dTip:SetPoint("TOPLEFT", F.dIcon, "TOPLEFT", 0, 0)
  dTip:SetSize(DETAIL_W, 34)
  setTip(dTip, function() return S.selRow and S.selRow.out end)
  F.dTip = dTip
  F.mats = {}
  for i = 1, 8 do
    local b = CreateFrame("Button", nil, dp)
    b:SetSize(DETAIL_W, 34)
    b:SetPoint("TOPLEFT", 0, -66 - (i - 1) * 36)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(30, 30)
    b.icon:SetPoint("LEFT", 0, 0)
    -- 3.12.: „název · N na kus · na 9×: 36 · máš 253“ se do velkého písma nevešlo (useknuté „…“)
    b.text = fs(b, "FHFontHighlight", DETAIL_W - 192)
    b.text:SetPoint("LEFT", 36, 0)
    pcall(b.text.SetWordWrap, b.text, false)
    b.price = fs(b, "FHFontHighlightSmall", 150, "RIGHT")
    b.price:SetPoint("RIGHT", 0, 0)
    setTip(b, function(self) return self.id end)
    F.mats[i] = b
  end
  -- 3.12.: kde recept koupit / kdo ho naučí – všechna místa od nejbližšího, klik = bod na mapě (místo materiálů)
  F.place = {}
  for i = 1, 8 do
    local b = btn(dp, "", DETAIL_W, 32, function(self) if self.t then FHProf_TrainerWaypoint(self.t, self.who) end end,
      "FHFontHighlight")
    b:SetPoint("TOPLEFT", 0, -66 - (i - 1) * 36)
    b:Hide()
    F.place[i] = b
  end
  F.dSum = fs(dp, "FHFontHighlightLarge", DETAIL_W)
  F.dSum:SetPoint("TOPLEFT", 0, -66 - 8 * 36 - 6)
  F.dMsg = fs(dp, "FHFontNormal", DETAIL_W)
  F.dMsg:SetPoint("TOPLEFT", 0, -66 - 8 * 36 - 64)
  -- profese zavřená -> první tlačítko ji otevře (pak jde vyrábět)
  F.craft1 = btn(dp, "Vyrobit 1×", 168, 52, function()
    if S.recipeVendor and S.selRow then
      S.where = (S.where ~= S.selRow.s) and S.selRow.s or nil
      FHProf_Refresh()
    elseif FHProf_CraftBlock(S.selRow) == "closed" and S.selRow then FHProf_OpenTrade(S.selRow.prof) else FHProf_Craft(1) end
  end)
  F.craft1:SetPoint("BOTTOMLEFT", 0, 18)
  F.craftN = btn(dp, "Vyrobit 5×", 168, 52, function() FHProf_Craft((FHProf_CraftQty(S.selRow))) end)
  F.craftN:SetPoint("LEFT", F.craft1, "RIGHT", 8, 0)
  F.craftAll = btn(dp, "Vyrobit vše", 204, 52, function() FHProf_Craft("all") end)
  F.craftAll:SetPoint("LEFT", F.craftN, "RIGHT", 8, 0)
  F.qtyBtn = btn(dp, "Kolikrát: 5×", 168, 36, function() FHProf_CycleQty() end, "FHFontNormal")
  F.qtyBtn:SetPoint("BOTTOMLEFT", F.craftN, "TOPLEFT", 0, 8)
  -- 4.12.: přidat / odebrat recept ze seznamu výroby (suroviny pak v aukci)
  F.wantBtn = btn(dp, "Chci vyrobit", 204, 36, function() FHProf_ToggleWant(S.selRow) end, "FHFontNormal")
  F.wantBtn:SetPoint("BOTTOMLEFT", F.craftAll, "TOPLEFT", 0, 8)
  -- jen v plánu: zpátky na nákupní seznam
  F.backBtn = btn(dp, "Zpět na nákup", 168, 36, function() FHProf_PlanBack() end, "FHFontNormal")
  F.backBtn:SetPoint("BOTTOMLEFT", F.craft1, "TOPLEFT", 0, 8)
  -- 4.12.: mimo plán na stejném místě: smazat celý seznam výroby (2 kliky)
  F.clearBtn = btn(dp, "Zrušit seznam", 168, 36, function() FHProf_ClearWant(S.prof) end, "FHFontNormal")
  F.clearBtn:SetPoint("BOTTOMLEFT", F.craft1, "TOPLEFT", 0, 8)
  F.clearBtn:Hide()
  -- 3.12.: průběh výroby (herní cast bar je pod naším oknem schovaný): pruh + „Vyrábím X  3 / 12“
  local cb = CreateFrame("StatusBar", nil, dp)
  cb:SetSize(DETAIL_W - 20, 26)
  cb:SetPoint("BOTTOMLEFT", F.backBtn, "TOPLEFT", 0, 10)
  pcall(cb.SetStatusBarTexture, cb, "Interface\\TargetingFrame\\UI-StatusBar")
  pcall(cb.SetStatusBarColor, cb, 1, 0.7, 0)
  pcall(cb.SetMinMaxValues, cb, 0, 1)
  local cbg = cb:CreateTexture(nil, "BACKGROUND")
  cbg:SetAllPoints()
  cbg:SetColorTexture(0, 0, 0, 0.6)
  cb.text = cb:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  cb.text:SetPoint("CENTER")
  cb:SetScript("OnUpdate", function(self) FHProf_CastTick() end)
  cb:Hide()
  F.cast = cb
  FHProf_PlaceDetail("recipes")

  -- ---- záložka Plán na skill ----
  local pp = CreateFrame("Frame", nil, f)
  pp:SetPoint("TOPLEFT", 0, -76)
  pp:SetPoint("BOTTOMRIGHT", 0, 0)
  F.planPane = pp
  local tl = fs(pp, "FHFontNormalLarge")
  tl:SetPoint("TOPLEFT", 16, -12)
  tl:SetText(tx("Cílový skill:"))
  local function tgt(d) return function() FHProf_TargetStep(d) end end
  F.tm25 = btn(pp, "-25", 64, 38, tgt(-25)); F.tm25:SetPoint("TOPLEFT", 150, -2)
  F.tm5 = btn(pp, "-5", 56, 38, tgt(-5)); F.tm5:SetPoint("LEFT", F.tm25, "RIGHT", 4, 0)
  F.tText = fs(pp, "FHFontNormalHuge", 80, "CENTER"); F.tText:SetPoint("LEFT", F.tm5, "RIGHT", 4, 0)
  F.tp5 = btn(pp, "+5", 56, 38, tgt(5)); F.tp5:SetPoint("LEFT", F.tText, "RIGHT", 4, 0)
  F.tp25 = btn(pp, "+25", 64, 38, tgt(25)); F.tp25:SetPoint("LEFT", F.tp5, "RIGHT", 4, 0)
  F.planHead = fs(pp, "FHFontHighlight", 540)
  pcall(F.planHead.SetWordWrap, F.planHead, false)   -- jeden řádek, ať varování nepřekryje první krok
  F.planHead:SetPoint("TOPLEFT", 16, -48)
  F.prow = {}
  local pl = CreateFrame("Frame", nil, pp)
  pl:SetPoint("TOPLEFT", 12, -72)
  pl:SetSize(540, PROWS * 44)
  pcall(pl.EnableMouseWheel, pl, true)
  pl:SetScript("OnMouseWheel", function(_, d) FHProf_PlanPage(d > 0 and -1 or 1) end)
  for i = 1, PROWS do
    local b = CreateFrame("Button", nil, pl)
    b:SetSize(540, 42)
    b:SetPoint("TOPLEFT", 0, -(i - 1) * 44)
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.08)
    b.sel = b:CreateTexture(nil, "BACKGROUND")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.18)
    b.sel:Hide()
    b.a = fs(b, "FHFontHighlightLarge", 530)
    b.a:SetPoint("TOPLEFT", 4, -3)
    pcall(b.a.SetWordWrap, b.a, false)
    b.b = fs(b, "FHFontNormalSmall", 530)
    b.b:SetPoint("BOTTOMLEFT", 4, 3)
    pcall(b.b.SetWordWrap, b.b, false)
    -- 3.12.: klik na krok ukáže recept vpravo přímo v plánu (dřív přepnul na Recepty)
    b:SetScript("OnClick", function(self) if self.s then FHProf_PlanPick(self.s) end end)
    setTip(b, function(self) return self.out end)
    F.prow[i] = b
  end
  F.pUp = btn(pp, "<", 60, 34, function() FHProf_PlanPage(-1) end)
  F.pUp:SetPoint("TOPLEFT", 12, -(78 + PROWS * 44))
  F.pPage = fs(pp, "FHFontNormal", 160, "CENTER")
  F.pPage:SetPoint("LEFT", F.pUp, "RIGHT", 6, 0)
  F.pDown = btn(pp, ">", 60, 34, function() FHProf_PlanPage(1) end)
  F.pDown:SetPoint("LEFT", F.pPage, "RIGHT", 6, 0)

  local sx = 570
  -- pravá strana plánu: nákupní seznam + kolik to stojí (schová se, když je vpravo vybraný recept)
  local sp = CreateFrame("Frame", nil, pp)
  sp:SetPoint("TOPLEFT", 0, 0)
  sp:SetPoint("BOTTOMRIGHT", 0, 0)
  F.shopPane = sp
  local st = fs(sp, "FHFontNormalLarge", 530)
  st:SetPoint("TOPLEFT", sx, -12)
  -- 4.12.: nadpis na 1 řádek (vysvětlivka „máš / modře“ je pod seznamem u stránek)
  pcall(st.SetWordWrap, st, false)
  st:SetText(tx("Nákupní seznam"))
  F.shop = {}
  for i = 1, SHOP_ROWS do
    local b = CreateFrame("Button", nil, sp)
    b:SetSize(530, SHOP_STEP - 2)
    b:SetPoint("TOPLEFT", sx, -42 - (i - 1) * SHOP_STEP)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(28, 28)
    b.icon:SetPoint("LEFT", 0, 0)
    b.text = fs(b, "FHFontHighlight", 330)
    b.text:SetPoint("LEFT", 34, 0)
    pcall(b.text.SetWordWrap, b.text, false)
    -- cena na 2 řádky (částka + zdroj / ks · cena za kus): písmo nejvýš 12, ať se vejde do výšky řádku
    b.price = fs(b, "FHFontHighlightRow", 166, "RIGHT")
    b.price:SetPoint("RIGHT", 0, 0)
    setTip(b, function(self) return self.id end)
    F.shop[i] = b
  end
  local shopEnd = -42 - SHOP_ROWS * SHOP_STEP
  pcall(sp.EnableMouseWheel, sp, true)
  sp:SetScript("OnMouseWheel", function(_, d) FHProf_ShopPage(d > 0 and -1 or 1) end)
  F.shopMore = fs(sp, "FHFontDisableSmall", 530, "RIGHT")
  F.shopMore:SetPoint("TOPLEFT", sx, shopEnd - 2)
  -- kolik to bude stát: popisky vlevo, částky zarovnané vpravo (3.12.); 4.12.: popisky bez zalamování
  -- (zalomený popisek posunul řádky vlevo proti částkám vpravo) a vše pod sebou podle skutečné výšky
  local line = sp:CreateTexture(nil, "ARTWORK")
  line:SetColorTexture(1, 0.82, 0, 0.35)
  line:SetSize(530, 1)
  line:SetPoint("TOPLEFT", F.shopMore, "BOTTOMLEFT", 0, -4)
  F.costL = fs(sp, "FHFontHighlight", 384)
  pcall(F.costL.SetWordWrap, F.costL, false)
  F.costL:SetPoint("TOPLEFT", line, "BOTTOMLEFT", 0, -6)
  F.costR = fs(sp, "FHFontHighlight", 146, "RIGHT")
  F.costR:SetPoint("TOPRIGHT", line, "BOTTOMRIGHT", 0, -6)
  F.shopSum = fs(sp, "FHFontNormalSmall", 530)
  F.shopSum:SetPoint("TOPLEFT", F.costL, "BOTTOMLEFT", 0, -8)
  F.trainer = fs(sp, "FHFontNormal", 340)
  F.trainer:SetPoint("TOPLEFT", F.shopSum, "BOTTOMLEFT", 0, -6)
  F.sendBtn = btn(sp, "Nákup poslat do aukce", 270, 48, function()
    if FHProf_SendToAH(S.plan) then FHProf_Refresh() end
  end)
  F.sendBtn:SetPoint("BOTTOMLEFT", sx, 18)
  F.clearBtn = btn(sp, "Smazat z aukce", 160, 48, function() FHProf_ClearAH(S.prof); FHProf_Refresh() end, "FHFontNormal")
  F.clearBtn:SetPoint("LEFT", F.sendBtn, "RIGHT", 6, 0)
  F.wpBtn = btn(sp, "Trenér na mapu", 180, 40, function() FHProf_TrainerWaypoint(S.trainerPick) end, "FHFontNormal")
  -- vpravo vedle textu o trenérovi (nad tlačítky dole se při velkém písmu překrýval s textem)
  F.wpBtn:SetPoint("TOPRIGHT", F.trainer, "TOPRIGHT", 190, 0)

  f:Hide()
  return f
end

-- ===== herní okno profese pod naším: neviditelné a mimo obrazovku (zůstává otevřené – výroba jde přes něj) =====
-- (společné s oknem aukce, Common.lua; kurzor ConsolePortu tak nesjede na schované herní okno)
local function blizzFrames() return { ProfessionsFrame, TradeSkillFrame } end
local function stillHidden() return F.frame and F.frame:IsShown() end
function FHProf_Blizz(hide)
  for _, bf in ipairs(blizzFrames()) do FH.HideOffscreen(bf, hide, stillHidden) end
end
function FHProf_BlizzHidden()
  for _, bf in ipairs(blizzFrames()) do if FH.IsHiddenOffscreen(bf) then return true end end
  return false
end

-- ConsolePort (kurzor ovladače na Steam Decku): dokud je okno otevřené, má kurzor jen naše okna (Common.lua)
function FHProf_CursorFocus(on) return FH.CursorFocus(F.frame, on) end

function FHProf_ApplyFit()
  local f = F.frame
  if not f then return end
  if DB.fit == false or not FH.FitScale(f, W, H) then
    f:SetScale(DB.scale or 1)
    f:ClearAllPoints()
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
  end
  if F.fitBtn then F.fitBtn:SetText(tx(DB.fit == false and "Celá obrazovka" or "Menší okno")) end
end

function FHProf_ToggleFit()
  DB.fit = (DB.fit == false) and true or false
  FHProf_ApplyFit()
end

function FHProf_Show(on)
  FHProf_Build()
  if on then
    FHProf_ApplyFit()
    if not S.prof then local mine = FHProf_MyProfs(); S.prof = mine[1] end
    F.frame:Show()
    FHProf_Blizz(S.liveProf ~= nil and FHProf_Ready() and DB.replace ~= false and not S.orig)
    FHProf_CursorFocus(true)
    FHProf_Refresh()
  else
    F.frame:Hide()
  end
end

function FHProf_Toggle()
  FHProf_Build()
  FHProf_Show(not F.frame:IsShown())
end

-- naše okno zavřené: herní okno zpátky; když běží profese, zavřít ji taky (jinak by zůstala neviditelná)
function FHProf_OnHide()
  -- Alt+Z (schovat celé UI) taky volá OnHide, ale okno je pořád „zobrazené“ -> profesi nezavírat
  if F.frame and F.frame:IsShown() then return end
  local wasHidden = FHProf_BlizzHidden()
  FHProf_Blizz(false)
  FHProf_CursorFocus(false)
  if wasHidden and not S.toOrig then
    local t = T()
    if t and t.CloseTradeSkill then pc(t.CloseTradeSkill) end
    if ProfessionsFrame and HideUIPanel then pc(HideUIPanel, ProfessionsFrame) end
  end
  S.toOrig = nil
end

-- „Původní okno“: herní okno profese zpátky, naše zavřít (do příštího otevření profese)
function FHProf_Original()
  S.orig, S.toOrig = true, true
  FHProf_Show(false)
end

function FHProf_SetTab(t)
  S.tab = t
  FHProf_Refresh()
end

function FHProf_CycleFilter()
  local i = 1
  for k, v in ipairs(FILTERS) do if v == S.filter then i = k end end
  S.filter = FILTERS[i % #FILTERS + 1]
  S.page = 1
  if S.filter == "gear" then S.sel = nil end   -- vybrat největší boost
  FHProf_Refresh()
end

function FHProf_CycleQty()
  S.qi = ((S.qi or 3) % #QTY) + 1
  FHProf_Refresh()
end

-- ===== rozcestník (4.12.): karty profesí, stejná komponenta jako aukce (FH.CardList v suite/Common.lua) =====
-- Klik na kartu = rozbalit, klik na pohled = rovnou otevřít okno profesí na něm. Okno Profese i hlavní okno.
F.VIEWS = {
  { view = "recipes", title = "Recepty", accent = { 1, 0.82, 0 } },
  { view = "skill", title = "Dá skill", accent = { 1, 0.5, 0.25 } },
  { view = "plan", title = "Plán na skill", accent = { 0.25, 0.75, 1 } },
  { view = "gear", title = "Můj boost", accent = { 0.25, 1, 0.25 } },
}

-- profese postavy (uložené + živá); onPick(sub) = otevřít pohled, repaint() = překreslit po rozbalení
function FHProf_CardSections(onPick, repaint)
  local list = FHProf_MyProfs()
  if S.liveProf then
    local has = false
    for _, n in ipairs(list) do if n == S.liveProf then has = true end end
    if not has then table.insert(list, 1, S.liveProf) end
  end
  local openDB = DB and DB.cardOpen or {}
  if DB then DB.cardOpen = openDB end
  local function toggle(d, open) openDB[d.key] = open; if repaint then repaint() end end
  local cards = {}
  for _, prof in ipairs(list) do
    local rank, max = FHProf_Rank(prof)
    local n, k = #FHProf_Recipes(prof), 0
    for _ in pairs(FHProf_Known(prof)) do k = k + 1 end
    local target = DB and DB.target and DB.target[prof]
    local texts = {
      recipes = string.format("%d receptů, umíš %d", n, k),
      skill = "co ti teď dá skill",
      plan = target and ("cíl " .. target .. ": co vyrobit a koupit") or "co vyrobit a koupit na další skill",
      gear = "vylepšení tvé výbavy",
    }
    local subs = {}
    for _, v in ipairs(F.VIEWS) do
      if v.view ~= "gear" or (AHAdvisor_GEAR_PROFS and AHAdvisor_GEAR_PROFS[prof]) then
        subs[#subs + 1] = { key = prof .. " -> " .. v.view, prof = prof, view = v.view, title = v.title,
                            text = texts[v.view], accent = v.accent, onClick = onPick }
      end
    end
    local open = openDB[prof]
    if open == nil then open = (prof == S.prof) or #list == 1 end   -- nerozhodnuto: aktuální profese rozbalená
    cards[#cards + 1] = { key = prof, title = prof, rank = rank, max = max, subs = subs, open = open, onToggle = toggle,
      stats = string.format("%d receptů  ·  |cff40ff40umíš %d|r%s", n, k,
        (S.liveProf == prof and FHProf_Ready()) and "  ·  |cffffd200okno profese otevřené|r" or "") }
  end
  if #cards == 0 then
    cards[1] = { key = "-", title = "Zatím nic uloženého", stats = "otevři profesi ze spellbooku – pak se tu ukáže" }
  end
  return { { title = "Moje profese", cards = cards } }
end

-- otevřít okno profesí rovnou na profesi a pohledu (recipes / skill / gear = Recepty s filtrem, plan)
function FHProf_OpenAt(prof, view)
  FHProf_Build()
  if prof then FHProf_SetProf(prof) end
  if view == "plan" then
    S.tab = "plan"
  else
    S.tab = "recipes"
    local flt = (view == "skill" or view == "gear") and view or "known"
    if S.filter ~= flt then
      S.filter, S.page = flt, 1
      if flt == "gear" then S.sel = nil end
    end
  end
  if F.frame:IsShown() then FHProf_Refresh() else FHProf_Show(true) end
end

function FHProf_DrawCards()
  F.cards:Render(FHProf_CardSections(function(d) FHProf_OpenAt(d.prof, d.view) end, FHProf_Refresh))
end

function FHProf_CycleProf()
  local list = FHProf_MyProfs()
  if S.liveProf then
    local has = false
    for _, n in ipairs(list) do if n == S.liveProf then has = true end end
    if not has then table.insert(list, 1, S.liveProf) end
  end
  if #list == 0 then return end
  local i = 0
  for k, n in ipairs(list) do if n == S.prof then i = k end end
  FHProf_SetProf(list[i % #list + 1])
  FHProf_Refresh()
end

function FHProf_Page(d)
  S.page = math.max(1, math.min(S.pages or 1, (S.page or 1) + d))
  FHProf_Refresh()
end

function FHProf_PlanPage(d)
  S.planPage = math.max(1, math.min(S.planPages or 1, (S.planPage or 1) + d))
  FHProf_Refresh()
end

function FHProf_TargetStep(d)
  if not S.prof then return end
  local rank = FHProf_Rank(S.prof)
  DB.target = DB.target or {}
  DB.target[S.prof] = math.min(300, math.max(rank + 1, FHProf_Target(S.prof) + d))
  S.plan, S.planPage, S.shopPage = nil, 1, 1
  FHProf_Refresh()
end

-- detail receptu do záložky Recepty (vpravo vedle seznamu) nebo Plán (místo nákupního seznamu)
function FHProf_PlaceDetail(where)
  local dp = F.detail
  if not dp then return end
  if F.detailIn ~= where then
    F.detailIn = where
    local plan = where == "plan"
    dp:SetParent(plan and F.planPane or F.recipesPane)
    dp:ClearAllPoints()
    dp:SetPoint("TOPLEFT", plan and 562 or 510, plan and -2 or 0)
    dp:SetPoint("BOTTOMLEFT", plan and 562 or 510, 0)
    F.backBtn:SetShown(plan)
  end
  dp:Show()
end

-- plán: klik na krok -> recept vpravo (vybraný i v záložce Recepty), znovu klik / Zpět -> nákupní seznam
function FHProf_PlanPick(s)
  if S.planDetail and S.sel == s then return FHProf_PlanBack() end
  S.sel, S.selTip, S.planDetail, S.msg = s, nil, true, nil
  FHProf_Refresh()
end

function FHProf_PlanBack()
  S.planDetail = nil
  FHProf_Refresh()
end

function FHProf_ShopPage(d)
  S.shopPage = math.max(1, math.min(S.shopPages or 1, (S.shopPage or 1) + d))
  FHProf_Refresh()
end

-- jiná profese: výběr, stránky, plán a seznam od začátku
function FHProf_SetProf(prof)
  if S.prof ~= prof then
    S.prof = prof
    S.page, S.planPage, S.shopPage, S.sel, S.selRow, S.plan, S.list = 1, 1, 1, nil, nil, nil, nil
    S.planDetail = nil
  end
end

function FHProf_Select(s)
  S.sel = s
  -- vybraný recept na stránce, kde je
  local list = FHProf_List()
  for i, row in ipairs(list) do
    if row.s == s then S.page = math.floor((i - 1) / ROWS) + 1 end
  end
  FHProf_Refresh()
end

-- klávesy (Bindings.xml): další / předchozí recept
function FHProf_Move(d)
  if not (F.frame and F.frame:IsShown()) then return end
  if S.tab == "hub" then F.cards:ScrollBy(d * 60) return end   -- v rozcestníku šipky posouvají karty
  local list = S.list or FHProf_List()
  if #list == 0 then return end
  local idx = 0
  for i, row in ipairs(list) do if row.s == S.sel then idx = i end end
  idx = math.max(1, math.min(#list, idx + d))
  FHProf_Select(list[idx].s)
end

function FHProf_CraftKey()
  if F.frame and F.frame:IsShown() then FHProf_Craft(QTY[S.qi or 3]) end
end

-- ===== překreslení =====
local function color(d) return "|cff" .. ((DIFF[d] or DIFF[3])[1]) end

local function rowSub(row, rank)
  local parts = {}
  local wn = row.prof and FHProf_Want(row.prof)[row.s]
  if wn then parts[#parts + 1] = "|cff40c0ffchci " .. wn .. "×|r" end
  local tag = row.up and AHAdvisor_GearTag and AHAdvisor_GearTag(row.up, true)
  if tag then parts[#parts + 1] = tag end
  if row.learned then
    local c = FHProf_Calc(row)
    if c.can > 0 then parts[#parts + 1] = "|cff40ff40máš na " .. c.can .. "×|r" else parts[#parts + 1] = "|cff999999chybí suroviny|r" end
    if c.profit then
      parts[#parts + 1] = (c.profit >= 0 and "zisk " or "|cffff6060ztráta|r ") .. money(math.abs(c.profit))
    end
    if row.y and row.diff <= 2 then parts[#parts + 1] = string.format("%.0f %%", FHProf_Chance(row, rank) * 100) end
  else
    local t = SRC_TEXT[row.src or ""] or "jinde (drop / quest)"
    if row.req then t = t .. " od " .. row.req end
    if row.fee and row.fee > 0 then t = t .. " · " .. money(row.fee) end
    parts[#parts + 1] = t
  end
  return table.concat(parts, "  ·  ")
end

function FHProf_Refresh()
  local f = F.frame
  if not (f and f:IsShown()) then return end
  local prof = S.prof
  local rank, max = 0, 0
  if prof then rank, max = FHProf_Rank(prof) end
  local live = prof and S.liveProf == prof and FHProf_Ready()
  local hub = S.tab == "hub" or not prof
  F.cards.box:SetShown(hub)
  F.recipesPane:SetShown(not hub and S.tab == "recipes")
  F.planPane:SetShown(not hub and S.tab == "plan")
  F.tabRecipes:SetShown(not hub); F.tabPlan:SetShown(not hub)
  pc(F.profBtn.SetEnabled, F.profBtn, not hub)
  pc(F.tabRecipes.SetEnabled, F.tabRecipes, S.tab ~= "recipes")
  pc(F.tabPlan.SetEnabled, F.tabPlan, S.tab ~= "plan")
  F.origBtn:SetShown(live and true or false)
  if hub then
    F.title:SetText(tx("Profese  |cff888888– klik na profesi rozbalí pohledy, klik na pohled ho otevře|r"))
    FHProf_DrawCards()
    return
  end
  -- drobečky: Profese > profese skill > pohled
  local view = S.tab == "plan" and "Plán na skill" or ("Recepty: " .. FILTER_TEXT[S.filter])
  F.title:SetText(tx(string.format("Profese > %s  %d / %d > %s%s", prof, rank, max, view,
    live and "" or "   |cff888888(okno profese není otevřené – jen prohlížení a plán)|r")))
  if S.tab == "plan" then FHProf_DrawPlan() else FHProf_DrawRecipes(rank) end
end

-- vybraný recept (S.sel): z aktuálního seznamu, jinak dopočítaný (filtr ho skrývá / klik z plánu)
function FHProf_SelRow(list, rank)
  for _, row in ipairs(list or {}) do if row.s == S.sel then return row end end
  if not (S.sel and S.prof) then return nil end
  local row = FHProf_Row(S.prof, S.sel)
  local known = FHProf_Known(S.prof)
  row.learned = row.learned or known[S.sel] or false
  row.src, row.fee = FHProf_Source(S.prof, FHProf_Index(S.prof)[S.sel] or { s = S.sel }, known)
  if row.learned then row.src = "known" end
  if row.src ~= "known" and (FHProf_Index(S.prof)[S.sel] or {}).fav then row.src = "favor" end
  row.diff = FHProf_DiffAt(row, rank)
  return row
end

function FHProf_DrawRecipes(rank)
  FHProf_PlaceDetail("recipes")
  local list = FHProf_List()
  S.list = list
  if F.searchHint then F.searchHint:SetShown((S.search or "") == "") end
  F.filterBtn:SetText(tx("Filtr: " .. FILTER_TEXT[S.filter]))
  S.pages = math.max(1, math.ceil(#list / ROWS))
  S.page = math.max(1, math.min(S.page or 1, S.pages))
  F.pageText:SetText(tx(string.format("%d / %d  (%d receptů)", S.page, S.pages, #list)))
  if S.filter == "gear" and #list == 0 then
    -- prázdný Můj boost: proč (pod seznamem místo počítadla stránek)
    local dg = S.gearDiag or { n = 0, pend = 0, no = 0, worse = 0 }
    F.pageText:SetText(tx(S.gearNone and "výbava ještě není přečtená (/reload)"
      or string.format("%s (%d receptů: čeká %d, horší %d, nenosíš %d)",
        S.gearPending and "načítám data itemů…" or "nic tě teď nevylepší", dg.n, dg.pend, dg.worse, dg.no)))
  end
  -- nic vybraného: nejlevnější recept na skill teď (první krok plánu), jinak první v seznamu
  if S.filter == "gear" and not S.sel and list[1] then
    S.sel, S.selTip = list[1].s, nil   -- Můj boost: největší vylepšení
  elseif not S.sel and S.prof then
    local p = FHProf_Plan(S.prof, rank, math.min(300, rank + 5))
    S.sel = (p.steps[1] and p.steps[1].c.r.s) or (list[1] and list[1].s)
    S.selTip = p.steps[1] and true or nil
  end
  local selRow = FHProf_SelRow(list, rank)
  S.selRow = selRow
  for i = 1, ROWS do
    local b, row = F.rows[i], list[(S.page - 1) * ROWS + i]
    b.row = row
    if row then
      b.icon:SetTexture(row.icon or (row.out and C_Item and pc(C_Item.GetItemIconByID, row.out)) or 134400)
      b.name:SetText(color(row.diff) .. tx(row.name) .. "|r")
      b.sub:SetText(tx(rowSub(row, rank)))
      b.sel:SetShown(row.s == S.sel)
      b:Show()
    else
      b:Hide()
    end
  end
  FHProf_DrawDetail(selRow, rank)
end

-- 4.12.: materiály / místa / součet pod popisem receptu podle jeho skutečné výšky (3řádkový popis při velkém
-- písmu se kreslil přes materiály)
function FHProf_DetailLayout()
  local h = F.dInfo.GetStringHeight and F.dInfo:GetStringHeight()
  h = type(h) == "number" and h or 0
  local top = math.max(66, 38 + h + 10)
  for i = 1, #F.mats do
    F.mats[i]:ClearAllPoints(); F.mats[i]:SetPoint("TOPLEFT", 0, -top - (i - 1) * 36)
  end
  for i = 1, #F.place do
    F.place[i]:ClearAllPoints(); F.place[i]:SetPoint("TOPLEFT", 0, -top - (i - 1) * 36)
  end
  F.dSum:ClearAllPoints(); F.dSum:SetPoint("TOPLEFT", 0, -top - 8 * 36 - 6)
  F.dMsg:ClearAllPoints(); F.dMsg:SetPoint("TOPLEFT", F.dSum, "BOTTOMLEFT", 0, -10)
end

function FHProf_DrawDetail(row, rank)
  -- 3.12.: materiál počítat na tolik kusů, kolik nabízí tlačítko (v plánu = krok plánu, jinak Kolikrát)
  local n = FHProf_CraftQty(row)
  F.qtyBtn:SetText(tx("Kolikrát: " .. n .. "×"))
  F.craftN:SetText(tx("Vyrobit " .. n .. "×"))
  for i = 1, #F.mats do F.mats[i]:Hide() end
  if not row then
    F.dName:SetText(tx(S.prof and "Vyber recept vlevo." or ""))
    F.dInfo:SetText(""); F.dSum:SetText(""); F.dMsg:SetText(tx(S.msg or ""))
    F.dIcon:SetTexture(nil)
    if F.wantBtn then F.wantBtn:Hide() end
    FHProf_DrawClear()
    for _, b in ipairs({ F.craft1, F.craftN, F.craftAll }) do pc(b.SetEnabled, b, false) end
    return
  end
  local c = FHProf_Calc(row, n)
  F.dIcon:SetTexture(row.icon or (row.out and C_Item and pc(C_Item.GetItemIconByID, row.out)) or 134400)
  F.dName:SetText(color(row.diff) .. tx(row.name) .. "|r")
  local info = {}
  local d = DIFF[row.diff] or DIFF[3]
  if row.y and row.diff >= 0 and row.diff <= 2 then
    info[#info + 1] = string.format("%s (%.0f %%)", d[2], FHProf_Chance(row, rank) * 100)
  else
    info[#info + 1] = d[2]
  end
  if row.y then info[#info + 1] = string.format("žlutá %d · zelená %d · šedá %d", row.y, row.g, row.gr) end
  if row.cat then info[#info + 1] = row.cat end
  if not row.learned then
    local t = SRC_TEXT[row.src or ""] or "jinde (drop / quest)"
    if row.req then t = t .. " od skillu " .. row.req end
    if row.fee and row.fee > 0 then t = t .. " za " .. money(row.fee) end
    if row.src == "vendor" and row.rn then t = t .. " (" .. row.rn .. ")" end
    info[#info + 1] = "naučit: " .. t
    -- 3.12.: nejbližší místo (obchodník tvé frakce / trenér); všechna místa: tlačítko „Kde recept získat“
    local rv, who = FHProf_Places(row)
    if rv[1] then
      info[#info + 1] = string.format("|cffffffffnejblíž: %s %s – %s (%.0f, %.0f)|r%s", who or "", rv[1][2] or "?",
        rv[1][8] or "?", rv[1][6] or 0, rv[1][7] or 0, #rv > 1 and string.format(" |cff999999(+%d dalších)|r", #rv - 1) or "")
    end
  elseif S.selTip and S.sel == row.s then
    info[#info + 1] = "|cff40ff40nejlevnější skill teď|r"
  end
  -- 4.12.: o kolik výrobek vylepší výbavu přihlášené postavy (spec z Nastavení AH modulu)
  local up = row.out and AHAdvisor_GearUpgrade and AHAdvisor_GearUpgrade(row.out, me())
  local tag = up and AHAdvisor_GearTag(up)
  if tag then
    info[#info + 1] = "pro tebe (" .. (AHAdvisor_GearSpecName and AHAdvisor_GearSpecName(me()) or "?") .. "): " .. tag
  end
  F.dInfo:SetText(tx(table.concat(info, "   ")))
  FHProf_DetailLayout()
  for i, m in ipairs(c.mats) do
    local b = F.mats[i]
    if not b then break end
    b.id = m.id
    b.icon:SetTexture((C_Item and pc(C_Item.GetItemIconByID, m.id)) or 134400)
    -- 3.12.: „253 / 30“ nikdo nechápal -> „Light Leather  6 na kus · na 4×: 24 · máš 253“
    local ok = m.have >= m.need
    b.text:SetText(tx(string.format("%s  |cffffffff%d na kus|r%s  ·  %smáš %d|r", FHProf_ItemName(m.id), m.q,
      n > 1 and string.format("  ·  na %d×: |cffffffff%d|r", n, m.need) or "",
      ok and "|cff40ff40" or "|cffff6060", m.have)))
    b.price:SetText(tx(m.unit and (money(m.unit) .. " /ks  " .. (m.src or "")) or "cena ?"))
    b.where = FHProf_MatWhere(m.id, m.src)
    b:Show()
  end
  -- 3.12.: seznam míst (tlačítko „Kde recept získat“): místo materiálů, nejbližší první, klik = mapa
  for i = 1, #F.place do F.place[i]:Hide() end
  if S.where == row.s then
    local places, who = FHProf_Places(row)
    for i = 1, #F.mats do F.mats[i]:Hide() end
    for i, t in ipairs(places) do
      local b = F.place[i]
      if not b then break end
      b.t, b.who = t, who
      local d = t.dist and (t.dist < 1000 and string.format("~%d m", math.floor(t.dist * 0.9144 / 10 + 0.5) * 10)
        or string.format("~%.1f km", t.dist * 0.9144 / 1000)) or "jinde (jiný kontinent)"
      b:SetText(tx(string.format("%d. %s – %s (%.0f, %.0f)  |cffffd200%s|r", i, t[2] or "?", t[8] or "?",
        t[6] or 0, t[7] or 0, d)))
      b:Show()
    end
  end
  local sum = {}
  sum[#sum + 1] = "Materiál: " .. (c.cost and money(c.cost) or "?") .. " /ks"
  if c.value then
    sum[#sum + 1] = "výrobek: " .. money(c.value) .. ((c.ah and c.vend and c.ah > c.vend) and " (aukce)" or " (obchodník)")
  end
  if c.profit then sum[#sum + 1] = (c.profit >= 0 and "|cff40ff40zisk " or "|cffff6060ztráta ") .. money(math.abs(c.profit)) .. "|r" end
  F.dSum:SetText(tx(table.concat(sum, "   ")))
  F.dMsg:SetText(tx(S.msg or ""))
  FHProf_DrawClear()
  local wn = row.prof and FHProf_Want(row.prof)[row.s]
  if F.wantBtn then
    local n = FHProf_CraftQty(row)
    F.wantBtn:SetText(tx(not wn and ("Chci vyrobit " .. n .. "×")
      or wn == n and ("V seznamu " .. wn .. "× (klik = pryč)") or ("V seznamu " .. wn .. "× -> změnit na " .. n .. "×")))
    F.wantBtn:Show()
  end
  local block = FHProf_CraftBlock(row)
  local can = (not block and FHProf_Avail(row)) or 0
  local qn, fromPlan = FHProf_CraftQty(row)
  F.craftN:SetText(tx("Vyrobit " .. qn .. "×" .. (fromPlan and " (plán)" or "")))
  F.craftAll:SetText(tx("Vyrobit vše (" .. can .. ")"))
  -- profese zavřená: první tlačítko = Otevřít profesi; recept neumíš a prodává ho obchodník = Obchodník na mapu
  -- 3.12.: recept neumíš -> „Kde recept získat (N)“ = seznam všech míst (obchodníci / trenéři) od nejbližšího
  local nPlaces = not row.learned and #(FHProf_Places(row)) or 0
  local rvShop = nPlaces > 0 or nil
  S.recipeVendor = rvShop
  if not rvShop and S.where then S.where = nil end
  F.craft1:SetText(tx(rvShop and (S.where == row.s and "Zpět na materiál" or ("Kde recept získat\n(" .. nPlaces .. " míst)"))
    or block == "closed" and "Otevřít profesi" or "Vyrobit 1×"))
  pc(F.craft1.SetEnabled, F.craft1, rvShop ~= nil or block == nil or block == "closed")
  pc(F.craftN.SetEnabled, F.craftN, block == nil)
  pc(F.craftAll.SetEnabled, F.craftAll, block == nil)
  -- proč nejde vyrábět (když nic jiného nehlásí)
  if block and not S.msg then
    F.dMsg:SetText(tx(block == "closed" and "Vyrábět jde jen s otevřeným oknem profese – klikni Otevřít profesi." or block))
  end
end

function FHProf_DrawPlan()
  local prof = S.prof
  for i = 1, PROWS do F.prow[i]:Hide() end
  for i = 1, #F.shop do F.shop[i]:Hide() end
  if not prof then F.planHead:SetText(""); F.shopSum:SetText(""); F.trainer:SetText(""); return end
  local rank = FHProf_Rank(prof)
  local target = FHProf_Target(prof)
  F.tText:SetText(target)
  if not S.plan or S.plan.prof ~= prof or S.plan.to ~= target then
    S.plan = FHProf_Plan(prof, rank, target)
  end
  local plan = S.plan
  local head = string.format("%s %d -> %d: %d kroků, výrob ~%d", prof, rank, plan.reached, #plan.steps,
    (function() local n = 0; for _, st in ipairs(plan.steps) do n = n + st.crafts end; return n end)())
  if #plan.warn > 0 then head = head .. "   |cffff6060" .. table.concat(plan.warn, "; ") .. "|r" end
  F.planHead:SetText(tx(head))
  -- řádky: hodnosti a kroky podle skillu
  local items = {}
  local ri = 1
  for _, st in ipairs(plan.steps) do
    while plan.ranks[ri] and plan.ranks[ri].at <= st.from do
      items[#items + 1] = { rank = plan.ranks[ri] }
      ri = ri + 1
    end
    items[#items + 1] = { st = st }
  end
  while plan.ranks[ri] do items[#items + 1] = { rank = plan.ranks[ri] }; ri = ri + 1 end
  S.planPages = math.max(1, math.ceil(#items / PROWS))
  S.planPage = math.max(1, math.min(S.planPage or 1, S.planPages))
  F.pPage:SetText(string.format("%d / %d", S.planPage, S.planPages))
  -- průběžný součet (materiál + učení + hodnosti) do konce každého řádku
  local run, paid = 0, {}
  for _, it in ipairs(items) do
    if it.rank then run = run + (it.rank.cost or 0)
    else
      local c = it.st.c
      if c.cost then run = run + c.cost * it.st.crafts end
      if not paid[c] and c.src ~= "known" and c.src ~= "start" then run = run + (c.fee or 0) end
      paid[c] = true
    end
    it.run = run
  end
  -- vpravo vybraný recept (klik na krok), jinak nákupní seznam
  local detail = S.planDetail and S.sel and true or false
  F.shopPane:SetShown(not detail)
  if detail then
    FHProf_PlaceDetail("plan")
    S.selRow = FHProf_SelRow(nil, rank)
    FHProf_DrawDetail(S.selRow, rank)
  elseif F.detailIn == "plan" then
    F.detail:Hide()
  end
  for i = 1, PROWS do
    local it, b = items[(S.planPage - 1) * PROWS + i], F.prow[i]
    b.s, b.out, b.learned = nil, nil, nil
    b.sel:Hide()
    if it and it.rank then
      local rk = it.rank
      local where = rk.item and ("kniha " .. FHProf_ItemName(rk.item)) or (rk.quest and "quest") or "u trenéra"
      b.a:SetText(tx(string.format("|cffffd100%d: hodnost %s (strop %d) – %s|r", rk.at, rk.name, rk.cap, where)))
      b.b:SetText(tx(string.format("%s · jde už od skillu %d a levelu %d  |cff999999· do teď %s|r",
        money(rk.cost), rk.req or 0, rk.level or 0, money(it.run))))
      b:Show()
    elseif it then
      local st = it.st
      local c = st.c
      b.s, b.out, b.learned = c.r.s, c.row.out, c.src == "known" or c.src == "start"
      b.sel:SetShown(detail and c.r.s == S.sel)
      b.a:SetText(tx(string.format("%d-%d  %s%s|r  ×%d", st.from, st.to, color(FHProf_DiffAt(c.r, st.from)), c.r.n, st.crafts)))
      local how = SRC_TEXT[c.src] or "?"
      if not b.learned then
        how = "|cffffd100naučit: " .. how .. (c.fee and c.fee > 0 and (" " .. money(c.fee)) or (c.feeKnown and "" or " (cena ?)")) .. "|r"
      end
      -- 3.12.: krátce – materiál celkem za krok a průběžný součet plánu (cena za kus je v detailu po kliku)
      b.b:SetText(tx(string.format("%s · materiál %s  |cff999999· do teď %s|r", how,
        c.cost and money(c.cost * st.crafts) or "?", money(it.run))))
      b:Show()
    end
  end
  -- nákupní seznam: nejdřív co koupit (od nejdražšího), stránky kolečkem myši
  S.shopPages = math.max(1, math.ceil(#plan.mats / SHOP_ROWS))
  S.shopPage = math.max(1, math.min(S.shopPage or 1, S.shopPages))
  for i = 1, SHOP_ROWS do
    local m, b = plan.mats[(S.shopPage - 1) * SHOP_ROWS + i], F.shop[i]
    if m then
      b.id = m.id
      b.icon:SetTexture((C_Item and pc(C_Item.GetItemIconByID, m.id)) or 134400)
      local col = m.buy > 0 and "|cffff9050" or ((m.alt or 0) > 0 and "|cff80c0ff") or "|cff40ff40"
      local alts = ""
      for k, a in ipairs(m.altBy or {}) do
        if k > 2 then break end
        alts = alts .. string.format(", |cff80c0ff%s %d|r", a.name, a.n)
      end
      b.text:SetText(tx(string.format("%s%s|r  %d (máš %d%s)", col, FHProf_ItemName(m.id), m.need, m.have, alts)))
      if m.buy > 0 then
        local where = m.src == "obchod" and "|cff80c0ffobchodník|r" or "|cffffd100aukce|r"
        b.price:SetText(tx(string.format("%s  %s\n|cff999999%d ks · %s/ks%s|r", m.unit and money(m.unit * m.buy) or "?",
          where, m.buy, m.unit and money(m.unit) or "?", m.src == "trh" and " obvykle" or "")))
      elseif (m.alt or 0) > 0 then
        b.price:SetText(tx(string.format("|cff80c0ffpošli si poštou|r\n|cff999999%d ks z %s|r", m.alt,
          (m.altBy[1] and m.altBy[1].name) or "jiné postavy")))
      else
        b.price:SetText(tx("|cff40ff40máš vše|r"))
      end
      b:Show()
    end
  end
  F.shopMore:SetText(tx("máš = bagy + banka, |cff80c0ffmodře jiné postavy|r" .. (S.shopPages > 1
    and string.format("   ·   strana %d / %d (kolečko myši)", S.shopPage, S.shopPages) or "")))
  -- kolik to bude stát
  local L, R = {}, {}
  local function row(label, c, unknown)
    L[#L + 1] = label
    R[#R + 1] = money(c) .. (unknown and " + ?" or "")
  end
  if plan.nAH > 0 then row(string.format("Suroviny z aukce (%d druhů)", plan.nAH), plan.buyAH, not plan.buyKnown) end
  if plan.nVend > 0 then row(string.format("Suroviny od obchodníka (%d)", plan.nVend), plan.buyVend) end
  if plan.learnFees > 0 then
    -- 3.12.: hráč se u trenéra učí všechno -> v ceně všechny recepty trenéra do cílového skillu
    local nT = #plan.trainAll
    for _, c in ipairs(plan.learn) do if c.src == "trainer" then nT = nT + 1 end end
    local nV = #plan.learn - (nT - #plan.trainAll)
    row(string.format("Naučit: trenér vše (%d)%s", nT, nV > 0 and string.format(" + obchodník (%d)", nV) or ""),
      plan.learnFees, plan.feeGuess)
  end
  if plan.rankFees > 0 then row("Hodnost u trenéra", plan.rankFees) end
  local total = plan.buyCost + plan.fees
  L[#L + 1] = "|cffffd100Celkem zaplatíš|r"
  R[#R + 1] = "|cffffd100" .. money(total) .. ((plan.buyKnown and not plan.feeGuess) and "" or " + ?") .. "|r"
  if plan.vendBack > 0 then
    L[#L + 1] = "|cff40ff40Po prodeji výrobků|r |cff999999(-" .. money(plan.vendBack) .. ")|r"
    R[#R + 1] = "|cff40ff40" .. money(math.max(0, total - plan.vendBack)) .. "|r"
  end
  -- 3.12.: hotovost, kterou musí mít TAHLE postava (trenér: recepty + hodnost, obchodník) – aukci může nakoupit jiná
  local cash, have = FHProf_PlanCash(plan), pc(GetMoney) or 0
  -- 3.12.: zlato ve schránce (poslané z jiné postavy, modul Pošta) se počítá – stačí si ho vybrat
  local mc = FHMailDB and FHMailDB.chars and FHMailDB.chars[me()]
  local inMail = (mc and mc.mailGold) or 0
  have = have + inMail
  if cash > 0 then
    L[#L + 1] = "Na místě (trenér + obchodník) potřebuješ"
    R[#R + 1] = money(cash)
    L[#L + 1] = have >= cash and ("|cff40ff40Máš u sebe|r" .. (inMail > 0 and " |cff999999(i ve schránce)|r" or ""))
      or "|cffff6060Chybí ti|r |cff999999(pošli poštou)|r"
    R[#R + 1] = have >= cash and ("|cff40ff40" .. money(have) .. "|r") or ("|cffff6060" .. money(cash - have) .. "|r")
  end
  FHProf_SaveCash(prof, cash)
  F.costL:SetText(tx(table.concat(L, "\n")))
  F.costR:SetText(tx(table.concat(R, "\n")))
  F.shopSum:SetText(tx(FHProf_InAH(prof) and ("|cff40ff40V aukci: záložka Profese -> " .. FHProf_PlanKey(prof) .. "|r")
    or (plan.mats[1] and "materiál, který už máš, se nepočítá" or "")))
  -- trenér: na hodnost, jinak na recepty
  local r1 = plan.ranks[1]
  local need = r1 and not r1.item and not r1.quest and (({ Journeyman = 2, Expert = 4, Artisan = 8 })[r1.name]) or nil
  local tr = FHProf_Trainers(prof, need)
  S.trainerPick = tr[1]
  if tr[1] then
    local lines = {}
    for i = 1, math.min(2, #tr) do
      local t = tr[i]
      lines[#lines + 1] = string.format("%s – %s (%s %.0f, %.0f)", t[2], t[3] or "", t[8] or "?", t[6] or 0, t[7] or 0)
    end
    -- kolik u trenéra teď (recepty, na které už máš skill) – učíš se všechno
    local rank = FHProf_Rank(prof) or 0
    local nowN, nowC = 0, 0
    for _, c in ipairs(plan.trainAll) do if (c.req or 999) <= rank then nowN, nowC = nowN + 1, nowC + c.fee end end
    for _, c in ipairs(plan.learn) do
      if c.src == "trainer" and (c.req or 999) <= rank then nowN, nowC = nowN + 1, nowC + (c.fee or 0) end
    end
    F.trainer:SetText(tx("Trenér: " .. table.concat(lines, "\n")
      .. (nowN > 0 and string.format("\n|cffffffffTeď se můžeš naučit %d receptů za %s|r", nowN, money(nowC)) or "")))
  else
    F.trainer:SetText("")
  end
  F.wpBtn:SetShown(tr[1] ~= nil)
  pc(F.sendBtn.SetEnabled, F.sendBtn, #plan.mats > 0 and AHAdvisorDB ~= nil)
  F.clearBtn:SetShown(FHProf_InAH(prof) and true or false)
end

-- ===== události =====
local refreshPending = false
local function later(fn, d)
  if C_Timer and C_Timer.After then C_Timer.After(d or 0.3, fn) else fn() end
end
function FHProf_RefreshSoon()
  if refreshPending then return end
  refreshPending = true
  later(function() refreshPending = false; FHProf_Refresh() end, 0.4)
end

function FHProf_TradeShow()
  if not S.open then return end   -- mezitím zavřeno (SHOW se zpracuje se zpožděním)
  if not FHProf_Scan() then
    -- seznam ještě není hotový (TRADE_SKILL_LIST_UPDATE přijde za chvíli) nebo cizí profese
    S.waiting = true
    return
  end
  S.waiting = nil
  FHProf_SetProf(S.liveProf)
  if S.tab == "hub" then S.tab = "recipes" end   -- otevřená profese = rovnou její recepty
  if DB.replace ~= false and not S.orig then FHProf_Show(true)
  elseif F.frame and F.frame:IsShown() then FHProf_Refresh() end
end

local ev = CreateFrame("Frame")
F.ev = ev
for _, e in ipairs({ "ADDON_LOADED", "TRADE_SKILL_SHOW", "TRADE_SKILL_CLOSE", "TRADE_SKILL_LIST_UPDATE",
                     "TRADE_SKILL_DATA_SOURCE_CHANGED", "BAG_UPDATE_DELAYED", "SKILL_LINES_CHANGED",
                     "GET_ITEM_INFO_RECEIVED", "ITEM_DATA_LOAD_RESULT", "PLAYER_LOGOUT" }) do
  pcall(ev.RegisterEvent, ev, e)
end
-- kouzla jen hráče (výroba)
for _, e in ipairs({ "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_INTERRUPTED",
                     "UNIT_SPELLCAST_FAILED" }) do
  if not (ev.RegisterUnitEvent and pcall(ev.RegisterUnitEvent, ev, e, "player")) then pcall(ev.RegisterEvent, ev, e) end
end
ev:SetScript("OnEvent", function(_, event, a1, a2, a3)
  if event:sub(1, 15) == "UNIT_SPELLCAST_" then
    if a1 == "player" then FHProf_CastEvent(event, a3) end
    return
  end
  if event == "ADDON_LOADED" then
    if a1 ~= "ForeverHelper" then return end
    FHProfDB = FHProfDB or {}
    DB = FHProfDB
    DB.chars = DB.chars or {}
    F.DB = DB
    SLASH_FHPROF1 = "/prof"
    SLASH_FHPROF2 = "/fhprof"
    SlashCmdList["FHPROF"] = function(msg)
      msg = (msg or ""):lower()
      if msg == "puvodni" or msg == "orig" then
        DB.replace = (DB.replace == false) and true or false
        P(DB.replace == false and "profese: zase herní okno (/prof puvodni = zpět na naše)" or "profese: naše velké okno")
      else
        FHProf_Toggle()
      end
    end
    return
  end
  if not DB then return end
  if event == "PLAYER_LOGOUT" then
    -- okna vyřazená z kurzoru ConsolePortu vrátit dřív, než si ConsolePort uloží nastavení
    FH.CursorReleaseAll()
  elseif event == "TRADE_SKILL_SHOW" then
    S.open, S.orig = true, nil
    later(FHProf_TradeShow, 0.2)
  elseif event == "TRADE_SKILL_CLOSE" then
    S.open, S.waiting, S.liveProf, S.live = false, nil, nil, {}
    FHProf_Dirty()
    if F.frame and F.frame:IsShown() then S.toOrig = true; FHProf_Show(false) end
  elseif event == "TRADE_SKILL_LIST_UPDATE" or event == "TRADE_SKILL_DATA_SOURCE_CHANGED" or event == "SKILL_LINES_CHANGED" then
    if not S.open then return end   -- SKILL_LINES_CHANGED chodí i při skillu zbraní
    if S.waiting then later(FHProf_TradeShow, 0.1); return end
    local old = S.liveProf
    if FHProf_Scan() then
      S.plan = nil
      if S.liveProf ~= old then FHProf_TradeShow(); return end   -- přepnutá profese bez CLOSE/SHOW
      -- herní okno se mohlo ukázat dřív, než byl seznam hotový -> znovu schovat
      if F.frame and F.frame:IsShown() and DB.replace ~= false and not S.orig then FHProf_Blizz(true) end
      FHProf_RefreshSoon()
    end
  elseif event == "BAG_UPDATE_DELAYED" then
    S.plan = nil
    FHProf_Dirty()
    FHProf_RefreshSoon()
  elseif event == "GET_ITEM_INFO_RECEIVED" or event == "ITEM_DATA_LOAD_RESULT" then
    if S.gearPending then FHProf_Dirty() end   -- Můj boost čekal na data itemů
    FHProf_RefreshSoon()
  end
end)
