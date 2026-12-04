-- AHAdvisor: panel vedle aukce, který podle plánu z advise.py radí, co koupit / vystavit.
--
-- Pravidla (kvůli ToS i bezpečí peněz):
--  * Nic neběží samo. Každé kliknutí nebo stisk klávesy = právě jedna akce ve hře.
--  * Nákup i vystavení jsou dvoukrokové: 1. stisk připraví (ukáže cenu), 2. stisk provede.
--  * Nad nákupní limit addon koupit nenechá, pod minimální cenu nevystaví.
--
-- Data plánu: Data.lua (AHAdvisorData) – generuje `python3 advise.py --export` při vypnuté hře.

local DATA = AHAdvisorData or { items = {}, budget = 0, generated = "?" }
local DB
-- 3.12.: klient Forever nemá starou GetItemInfo, jen C_Item.GetItemInfo (diagnostika z Decku: „attempt to call
-- a nil value“) -> věci bez cen z PC (vyrobené boty, ramena) se v Prodeji vůbec neukázaly
local function GetItemInfo(...)
  local f = _G.GetItemInfo or (C_Item and C_Item.GetItemInfo)
  if f then return f(...) end
end

local DURATION_ENUM = { [2] = 1, [8] = 2, [24] = 3 }   -- ověřeno: Forever nabízí 2 / 8 / 24 h
local RESULTS_MAX_AGE = 180                               -- s; starší výsledky hledání se obnoví
local SCAN_MAX = 20                                       -- kolik itemů max dohledat přesně po „Obnovit ceny“
-- ceny se zjišťují po dávkách: jeden dotaz se 269 itemy server 27.11. 3× odpojil (WOW51900319)
local PRICE_CHUNK = 50
local PRICE_FIRST = 12   -- 4.12.: první dávka v Nákupu (věci nejblíž limitu) menší, ať přijde hned
local MAX_ROWS_UI = 8   -- 1.12.: 8 vyšších řádků místo 10 (na Decku se kurzorem líp trefuje)

local state = {
  open = false,
  selected = nil,     -- itemID
  mode = "buy",       -- "buy" | "sell"
  results = {},       -- [itemID] = { kind = "commodity"|"item", rows = {...}, t = GetTime() }
  armed = nil,        -- připravená akce čekající na potvrzení
  status = "",
  market = {},        -- [itemID] = { min = cena/ks nebo nil, qty = ks, t = GetTime() } – živé ceny z aukce
}

BINDING_HEADER_AHADVISOR = "AH Advisor"   -- názvy jednotlivých kláves níž (za tx)

-- ===== pomocné =====

-- text pro písmo hry (bez háčků a šipek), peníze s mincemi: společné pro všechny moduly (Common.lua)
local tx = FH.tx

-- názvy kláves v nastavení WoW (Key Bindings -> AddOns -> AH Advisor) – bez háčků (písmo je neumí);
-- na Decku se klávesy namapují ve Steam Input na tlačítka (1 zmáčknutí = 1 akce)
BINDING_NAME_AHADVISOR_SEARCH = tx("Hledat vybraný item")
BINDING_NAME_AHADVISOR_ACTION = tx("Hlavní akce (KUP / VYSTAVIT / potvrdit / otevřít)")
BINDING_NAME_AHADVISOR_PREV = tx("Předchozí řádek (nahoru)")
BINDING_NAME_AHADVISOR_NEXT = tx("Další řádek (dolů)")
BINDING_NAME_AHADVISOR_BACK = tx("Zpět / zavřít (graf, detail, profese)")
BINDING_NAME_AHADVISOR_TABPREV = tx("Záložka vlevo")
BINDING_NAME_AHADVISOR_TABNEXT = tx("Záložka vpravo")
BINDING_NAME_AHADVISOR_CHART = tx("Graf ceny / zpět na detail")
BINDING_NAME_AHADVISOR_MODE = tx("Přepnout Nákup / Prodej")
BINDING_NAME_AHADVISOR_PRICES = tx("Obnovit ceny")

local function P(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99AHAdvisor|r: " .. tx(msg))
end

local money = FH.money

local function hourNow() return tonumber(date("%H")) end
local function today() return date("%Y-%m-%d") end

-- 2.12.: věci v bagu, ke kterým PC ceny neposlal (nákupní filtr je vyřadil: vysoká záloha, zbroj,
-- málo prodejů) – Prodej má ukazovat VŽDY všechno z bagu. Cena jen ze živé aukce: 1c pod nejlevnější
-- cizí nabídku, nejníž za nákupní cenu; bez historie (graf, šance prodeje). Viz AHAdvisor_BagOnly.
local bagOnly, bagSkip = {}, {}
local function item(id)
  -- DATA.sell = itemy mimo nákupní plán, jen pro prodej toho, co zbylo v bagu
  local it = (DATA.items and DATA.items[id]) or (DATA.sell and DATA.sell[id]) or bagOnly[id]
  -- PC nezná jméno (na forever-ah chybí) -> vzít ze hry, jakmile ho hra má v cache
  if it and not it._named then
    local n = it.name and it.name:find("^item %d+$") and C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)
    if n then it.name = n end
    if n or not (it.name or ""):find("^item %d+$") then it._named = true end
  end
  return it
end

-- záznam pro věc z bagu, kterou PC nezná (jen pro záložku Prodej). nil = na aukci nepatří (šedá věc
-- pro obchodníka, questová) nebo ji hra ještě nemá v cache (GetItemInfo ji načte, pak příští Refresh).
-- Záloha bez hry = 60 % vendor ceny za 24 h (config deposit_factor_24h); komodity ji berou přesně ze hry.
function AHAdvisor_BagOnly(id)
  if bagOnly[id] then return bagOnly[id] end
  if bagSkip[id] or not GetItemInfo then return nil end
  local name, _, quality, _, _, _, _, _, _, _, vendor, classID = GetItemInfo(id)
  if not name then
    -- 3.12.: info ze hry ještě není -> vyžádat (jinak by se věc v Prodeji neukázala nikdy)
    if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    return nil
  end
  if quality == 0 or classID == 12 then bagSkip[id] = true return nil end
  -- obvyklá cena z tabulky trhu (Data.lua mk = {tržní hodnota, prodá se za den, záloha/ks/h}):
  -- cena podle fronty a obvyklé ceny jako u itemů z plánu (queuePrice), i když to nikdo jiný neprodává
  local mk = DATA.mk and DATA.mk[id]
  bagOnly[id] = { name = name, bagOnly = true, duration = 24, sellTarget = mk and mk[1] or 0, sellFloor = 0,
                  spd = mk and mk[2] or nil, depPerHour = mk and mk[3] or 0.6 * (vendor or 0) / 24,
                  buyLimit = 0, units = 0, _named = true }
  return bagOnly[id]
end

-- záloha za vystavení qty kusů na hours hodin (celkem za aukci). Přesně ze hry
-- (CalculateCommodityDeposit – jen počítá, nic nevystavuje); jinak odhad z vendor ceny.
-- Hra bere vždy aspoň 1c za aukci, i u itemů bez vendor ceny (AHProbe 26.11.: 1 i 20 ks = 1c).
-- 4.12.: kusový item (výbava, bedýnky): CalculateCommodityDeposit pro něj vrací jen minimum 1c (Rotmender's
-- Garb „záloha 1c“, ve skutečnosti desítky stříbrných) -> CalculateItemDeposit na kus v bagu, jinak odhad
-- z vendor ceny (Gray Leather Boots: odhad 184c = vrácená záloha 184c).
function AHAdvisor_Deposit(id, hours, qty)
  qty = math.max(1, qty or 1)
  local dur = DURATION_ENUM[hours]
  local it = item(id)
  local dph = it and it.depPerHour
  if not dph then   -- 0 z exportu = opravdu bez zálohy (bedýnky bez vendor ceny), ne „nevím“
    -- věc bez vlastních dat z PC: z vendor ceny (stejný vzorec jako export: 0,6 × vendor za 24 h)
    local vendor = select(11, GetItemInfo(id))
    dph = 0.6 * (tonumber(vendor) or 0) / 24
  end
  local est = math.max(1, math.ceil(dph * hours * qty))
  -- odpověď hry „1c“ (minimum) platí jen u věcí, které i podle vendor ceny stojí 1c (bedýnky bez ceny)
  local function okv(v) return type(v) == "number" and v > 0 and (v > 1 or est <= 1) end
  local r = state.results[id]
  local isItem = (r and r.kind == "item") or (DB and DB.kinds and DB.kinds[id] == "item")
  if isItem and dur and AHAdvisor_ItemDeposit then
    local v = AHAdvisor_ItemDeposit(id, dur, qty)
    if okv(v) then return v end
  elseif dur and C_AuctionHouse and C_AuctionHouse.CalculateCommodityDeposit then
    local ok, v = pcall(C_AuctionHouse.CalculateCommodityDeposit, id, dur, qty)
    if ok and okv(v) then return v end
  end
  return est
end

-- kolik z count kusů se dá vystavit, aby záloha nepřesáhla money: (kusů, záloha za ně)
function AHAdvisor_DepositFit(id, hours, count, money)
  if count < 1 or AHAdvisor_Deposit(id, hours, 1) > money then return 0, 0 end
  local lo, hi = 1, count             -- záloha roste s počtem kusů -> půlení
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if AHAdvisor_Deposit(id, hours, mid) <= money then lo = mid else hi = mid - 1 end
  end
  return lo, AHAdvisor_Deposit(id, hours, lo)
end

-- minuty do nejbližšího začátku nákupní hodiny; v nákupní hodině 0
local function minutesUntil(hour)
  local h, m = tonumber(date("%H")), tonumber(date("%M"))
  if h == hour then return 0 end
  return ((hour - h) % 24) * 60 - m
end

-- doporučená možnost prodeje (z options)
local function planOption(it)
  for _, o in ipairs(it.options or {}) do
    if o.listHour == it.listHour and o.duration == it.duration then return o end
  end
  return nil
end

-- zisk za 1 ks, když se prodá: záloha se s penězi z prodeje vrátí (2.12.: dřív odečtená i tady)
local function netPerUnit(it)
  local o = planOption(it)
  return o and o.net or 0
end

-- záloha za 1 ks pro doporučenou délku aukce (propadne, jen když se neprodá)
local function depPerUnit(it)
  local o = planOption(it)
  if o and o.dep then return o.dep end
  return (it.depPerHour or 0) * ((o and o.duration) or it.duration or 24)
end
function AHAdvisor_DepUnit(id) local it = DATA.items[id]; return it and depPerUnit(it) or 0 end

-- očekávaný zisk za 1 ks: zisk při prodeji × šance − záloha tolikrát, kolikrát v průměru propadne
-- ((1 − šance) / šance; neprodané se vystaví znovu) – stejně jako analysis.dep_risk na PC
local function expNet(it)
  local h = it.hit or 0
  local hs = math.max(h, 0.2)
  return netPerUnit(it) * h - depPerUnit(it) * (1 - hs) / hs
end

-- stojí to za to? čistý zisk aspoň 10 % z nákupní ceny (drobky typu +1c za kus ne)
local MIN_MARGIN, MIN_PLAN_PROFIT = 0.10, 50
local PLAN_SHARE = 0.35    -- max podíl peněz na jeden item
local PLAN_MIN_EV = 0.05   -- další dávku přidat, jen když čeká aspoň 5 % očekávaného výnosu
local function worthIt(it)
  return netPerUnit(it) >= MIN_MARGIN * math.max(1, it.buyLimit or 0)
end

-- kolik kusů koupíš za své peníze, max kolik trh unese
-- cena, se kterou počítat „na kolik kusů máš“: živá nejnižší cena, když je pod limitem, jinak limit
local function effPrice(id, it)
  local p = it.buyLimit
  local m = id and state.market[id]
  if m and m.min and not m.approx and m.min < p then p = m.min end
  return math.max(1, p)
end

local function unitsPossible(it, id)
  return math.max(0, math.min(it.maxUnits or it.units or 0, math.floor(AHAdvisor_Spendable() / effPrice(id, it))))
end

-- zamknout, co se dá teď koupit: nejlevnější nabídka na AH je pod limitem, máš zlato aspoň na 1 kus
-- a item není vyřazený (deník / fronta). Volá se po načtení cen a po kliknutí na hlavičku.
-- o kolik je živá nejnižší cena pod limitem (0,3 = o 30 % levněji); záporné = nad limitem, -1 = neznámo
function AHAdvisor_UnderLimit(id)
  local it, m = DATA.items[id], state.market[id]
  local lim = it and it.buyLimit or 0
  if lim <= 0 or not (m and m.min) then return -1 end
  return (lim - m.min) / lim
end

function AHAdvisor_FreezeBuyable()
  local set, n = {}, 0
  for id, it in pairs(DATA.items or {}) do
    local m = state.market[id]
    if m and m.min and m.min <= (it.buyLimit or 0) and AHAdvisor_Spendable() >= m.min and not it.blocked
        and not (AHAdvisor_Loss and AHAdvisor_Loss(id))
        and AHAdvisor_ExpTotal(id) >= (AHAdvisor_MinProfit and AHAdvisor_MinProfit() or 0)
        and (not AHAdvisor_RoiOk or AHAdvisor_RoiOk(id)) then
      set[id] = true
      n = n + 1
    end
  end
  state.buyable, state.buyableN = set, n
end

-- očekávaný zisk za kolečko, když do itemu dáš peníze (ks × očekávaný zisk/ks se šancí a zálohou)
local function expectedTotal(it, id)
  return unitsPossible(it, id) * expNet(it)
end
function AHAdvisor_ExpTotal(id) local it = DATA.items[id]; return it and expectedTotal(it, id) or 0 end

local function marketPrice(id)
  local m = state.market[id]
  if m then return m.min or math.huge end
  local it = DATA.items[id]
  return (it.snapP10 or 0) > 0 and it.snapP10 or math.huge
end

local currentPlan   -- definováno níž (plán podle aktuálních peněz)

-- řazení tabulky: klíč -> (hodnota, vzestupně?)
local SORTS = {
  -- „Koupit?“: nejdřív nejlevnější vůči limitu (cena / limit), neznámá cena na konec
  time   = { function(id, it) return marketPrice(id) / math.max(1, it.buyLimit) end, true },
  name   = { function(id, it) return it.name end, true },
  limit  = { function(id, it) return it.buyLimit end, true },
  market = { function(id, it) return marketPrice(id) end, true },
  list   = { function(id, it) return minutesUntil(it.listHour) end, true },
  target = { function(id, it) return it.sellTarget end, false },
  net    = { function(id, it) return netPerUnit(it) end, false },
  roi    = { function(id, it) return netPerUnit(it) / math.max(1, it.buyLimit) end, false },
  -- výnos: očekávaný zisk (šance prodeje, záloha jen když propadne) / nákupní limit
  score  = { function(id, it) return expNet(it) / math.max(1, it.buyLimit) end, false },
  -- řazení podle zisku z PLÁNU (stálé číslo – nemění se kliknutím ani načtením nabídek, takže řádky
  -- neskáčou); itemy v plánu nahoře, pod nimi ostatní podle výnosu
  total  = { function(id, it)
      local n = currentPlan()[id]
      if n then return 1e9 + n * netPerUnit(it) end
      return expNet(it) / math.max(1, it.buyLimit)
    end, false },
  hit    = { function(id, it) return it.hit or 0 end, false },
  -- bag: doplněno za funkcí bagScan
}
SORTS.now = SORTS.time

local function sortSpec()
  local key = (DB and DB.sortKey) or "total"
  if not SORTS[key] then key = "total" end
  local asc = SORTS[key][2]
  if DB and DB.sortDesc ~= nil and DB.sortKey == key then asc = not DB.sortDesc end
  return key, asc
end

-- všechny itemy seřazené podle zvoleného sloupce (výchozí: kdy kupovat)
local itemList
itemList = function()
  local key, asc = sortSpec()
  local value = SORTS[key][1]
  -- „Koupitelné nahoře“ (tlačítko, výchozí zapnuto): co teď můžeš koupit, je nahoře, uvnitř skupin
  -- platí řazení z hlavičky. Skupiny jsou zamčené (state.buyable) – přepočítají se jen po načtení
  -- cen nebo kliknutí na hlavičku, ne při každém kliku nebo nákupu, ať řádky neskáčou.
  local grp = (DB and DB.buyableTop ~= false) and state.buyable or nil
  local function cmp(a, b)
    if grp and (grp[a] and true or false) ~= (grp[b] and true or false) then return grp[a] and true or false end
    local A, B = DATA.items[a], DATA.items[b]
    local va, vb = value(a, A), value(b, B)
    if va ~= vb then
      if asc then return va < vb else return va > vb end
    end
    return a < b
  end
  local all = {}
  -- jen itemy s úspěšností aspoň DB.minHit (výchozí 70 %; změna: /aha vyslo 60)
  local minHit = (DB and DB.minHit) or 0.7
  for id, it in pairs(DATA.items or {}) do
    if (it.hit or 0) >= minHit - 1e-9 and worthIt(it) then all[#all + 1] = id end
  end
  table.sort(all, cmp)
  return all
end
local fullList = itemList

-- posouvání tabulky Nákup (kolečko myši / šipky v hlavičce)
state.scroll = 0
local function clampScroll(n)
  state.scroll = math.max(0, math.min(state.scroll or 0, math.max(0, n - MAX_ROWS_UI)))
end

-- jen řádky, které jsou právě vidět. Tlačítko „Jen koupitelné“ (výchozí zapnuto, DB.buyableTop): jen
-- řádky s tlačítkem KUP (AHAdvisor_CanBuy) – ceny se ale stahují pro všechny (fullList), takže se řádek
-- objeví, jakmile jde koupit. Vybraný item a rozjednaný nákup zůstávají vidět. state.hiddenN = kolik
-- se schovalo (30.11.)
itemList = function()
  local all, hidden = {}, 0
  local only = DB and DB.buyableTop ~= false and AHAdvisor_CanBuy
  local a = state.armed
  -- 4.12.: během načítání (ceny / dohledávání nabídek) se NOVÝ řádek ukáže až po ověření nabídek.
  -- Dřív se objevil hned podle přehledu cen (nejnižší cena pod limitem) a po dohledání zase zmizel
  -- (pod tou cenou jen pár kusů, tvoje aukce, ztráta) – „něco se objeví a zmizí“. Řádky vidět už
  -- před načítáním (state.prevShown) zůstávají, dokud dohledání neřekne opak.
  local busy = state.pricesRest or state.pricesPending or state.pricesLater
    or (state.scanQ and #state.scanQ > 0) or state.scanWait
  local now, verifying = GetTime(), 0
  for _, id in ipairs(fullList()) do
    -- vybraný item jen když ho vybral klik (ne automatický výběr při otevření aukce)
    local picked = id == state.selected and id == state.clicked
    if not only or picked or id == state.pendingBuy or (a and a.itemID == id) then
      all[#all + 1] = id
    elseif AHAdvisor_CanBuy(id) then
      local r = state.results[id]
      if busy and not (r and now - r.t <= RESULTS_MAX_AGE) and not (state.prevShown and state.prevShown[id]) then
        verifying = verifying + 1
        hidden = hidden + 1
      else
        all[#all + 1] = id
      end
    else hidden = hidden + 1 end
  end
  state.verifyN = verifying
  state.hiddenN = hidden
  state.buyAll = all   -- celé (filtrované) pořadí pro pohyb klávesami (AHAdvisor_Move)
  clampScroll(#all)
  local list = {}
  for i = 1, MAX_ROWS_UI do
    if all[state.scroll + i] then list[#list + 1] = all[state.scroll + i] end
  end
  return list, #all
end

-- ===== bagy =====

-- poslední bag postavy: 0–4 + bag na suroviny (reagent bag, 4.12.: Forever ho přidal; dřív se nepočítal ->
-- nakoupené kůže, které hra dala do něj, addon „neviděl“ a KUP nabízel koupit znovu). Index z API hry
-- (Enum.BagIndex.ReagentBag / NUM_REAGENTBAG_SLOTS); starý klient bez něj = jen 0–4.
local function lastBag()
  local E = Enum and Enum.BagIndex
  local reag = E and E.ReagentBag
  if type(reag) == "number" and reag > 4 then return reag end
  return (NUM_BAG_SLOTS or 4) + (NUM_REAGENTBAG_SLOTS or 0)
end
function AHAdvisor_LastBag() return lastBag() end

local numSlots
-- 4.12.: diagnostika bagu na suroviny (jen čtení do SavedVariables, jednou za relaci): jaký index hra hlásí.
-- Volá se při změně bagů (BAG_UPDATE_DELAYED – chodí i po přihlášení / reloadu) a v Profesi; zapíše se,
-- až hra bagy opravdu zná (bag 0 má sloty)
function AHAdvisor_BagDiag()
  if not DB or state.bagDiagDone then return end
  if (numSlots(0) or 0) == 0 then return end
  state.bagDiagDone = true
  local E = Enum and Enum.BagIndex
  DB.bagDiag = { t = date("%Y-%m-%d %H:%M"), reagIdx = E and E.ReagentBag, numBag = NUM_BAG_SLOTS,
    numReag = NUM_REAGENTBAG_SLOTS, last = lastBag(), slots = {} }
  for b = 0, 6 do DB.bagDiag.slots[b + 1] = numSlots(b) or 0 end
end

numSlots = function(bag)   -- (local deklarovaný výš kvůli AHAdvisor_BagDiag)
  if C_Container and C_Container.GetContainerNumSlots then return C_Container.GetContainerNumSlots(bag) end
  if GetContainerNumSlots then return GetContainerNumSlots(bag) end
  return 0
end

local function slotItemID(bag, slot)
  if C_Container and C_Container.GetContainerItemID then return C_Container.GetContainerItemID(bag, slot) end
  if GetContainerItemID then return GetContainerItemID(bag, slot) end
  return nil
end

local function slotCount(bag, slot)
  if C_Container and C_Container.GetContainerItemInfo then
    local info = C_Container.GetContainerItemInfo(bag, slot)
    return info and info.stackCount or 0
  end
  if GetContainerItemInfo then
    local _, count = GetContainerItemInfo(bag, slot)
    return count or 0
  end
  return 0
end

local function bagScan(itemID)
  local total, firstBag, firstSlot, firstCount = 0, nil, nil, 0
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      if slotItemID(bag, slot) == itemID then
        local c = slotCount(bag, slot)
        total = total + c
        if not firstBag then firstBag, firstSlot, firstCount = bag, slot, c end
      end
    end
  end
  return total, firstBag, firstSlot, firstCount
end

SORTS.bag = { function(id) return (bagScan(id)) end, false }

-- ===== zboží na cestě (3.12.: koupený materiál chodí poštou -> plán chtěl koupit znovu) =====
-- DB.transit[guid] = { inbox = { [id] = ks v poště při poslední návštěvě schránky },
--                      since = { [id] = { n = koupeno od té doby, base = kolik bylo v bagu při 1. nákupu, t } } }
-- Na cestě = pošta + koupené od návštěvy schránky, mínus co mezitím přibylo v bagu (kdyby šlo rovnou do bagu).
local function myGUID() local ok, g = pcall(UnitGUID, "player"); return ok and g or nil end
local function transitOf(g, make)
  if not (DB and g) then return nil end
  if make then DB.transit = DB.transit or {} end
  local t = DB.transit and DB.transit[g]
  if not t and make then t = { inbox = {}, since = {} }; DB.transit[g] = t end
  return t
end

function AHAdvisor_TransitAdd(id, qty)
  local t = transitOf(myGUID(), true)
  if not (t and id and qty and qty > 0) then return end
  local s = t.since[id]
  if s then s.n = s.n + qty else t.since[id] = { n = qty, base = (bagScan(id)), t = time() } end
end

-- kolik kusů je postavě g na cestě (v poště / koupeno, ještě nedorazilo do bagu)
function AHAdvisor_Transit(g, id)
  local t = transitOf(g)
  if not (t and id) then return 0 end
  local n = (t.inbox and t.inbox[id]) or 0
  local s = t.since and t.since[id]
  if s then
    if g == myGUID() then n = n + math.max(0, s.n - math.max(0, (bagScan(id)) - s.base))
    else n = n + s.n end
  end
  return n
end

-- u schránky: všechno, co v poště leží (bez dobírky) = na cestě; nákupy „od návštěvy“ tím jsou započtené
function AHAdvisor_TransitScanInbox()
  local t = transitOf(myGUID(), true)
  if not (t and GetInboxNumItems) then return end
  local inbox = {}
  for i = 1, (GetInboxNumItems() or 0) do
    local ok, _, _, _, _, _, cod, _, hasItem = pcall(GetInboxHeaderInfo, i)
    if ok and hasItem and (cod or 0) == 0 then
      for j = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
        local ok2, name, id, _, count = pcall(GetInboxItem, i, j)
        if ok2 and name then
          if type(id) ~= "number" then   -- starší klient: name, texture, count -> id z odkazu
            count = select(3, GetInboxItem(i, j))
            local link = GetInboxItemLink and GetInboxItemLink(i, j)
            id = link and tonumber(link:match("item:(%d+)"))
          end
          if id then inbox[id] = (inbox[id] or 0) + (tonumber(count) or 1) end
        end
      end
    end
  end
  t.inbox, t.since = inbox, {}
end

-- při odhlášení: koupené, co mezitím dorazilo do bagu, odečíst (jiná postava bag nevidí); staré (30 dní) pryč
function AHAdvisor_TransitSettle()
  local t = transitOf(myGUID())
  if not t then return end
  for id, s in pairs(t.since or {}) do
    local now = (bagScan(id))
    s.n, s.base = math.max(0, s.n - math.max(0, now - s.base)), now
    if s.n <= 0 or (s.t and time() - s.t > 30 * 86400) then t.since[id] = nil end
  end
end

-- výchozí režim pro item: máš ho v bagu a (není nákupní hodina, nebo se vystavuje hned) -> prodej
local function autoMode(id)
  local it = item(id)
  if bagScan(id) > 0 and (hourNow() ~= it.buyHour or it.listHour == it.buyHour) then return "sell" end
  return "buy"
end

-- ===== rezerva: nikdy neutratit všechno, ať je na znovuvystavení neprodaného =====
-- rezerva = víc z: pevná částka (DB.reserve, výchozí 5s, /aha rezerva N) a 24h záloha za znovuvystavení
-- všeho, co máš na aukci a v bagu (z plánu). Nákupy (plán, počty kusů, „koupitelné“) počítají jen
-- s penězi nad rezervou; vystavení smí rezervu použít – na to je.
local RESERVE_DEFAULT = 500
local reserveCache = { t = -10, v = 0 }
function AHAdvisor_Reserve()
  local now = GetTime()
  if now - reserveCache.t < 2 then return reserveCache.v end
  local qty = {}
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      local id = slotItemID(bag, slot)
      if id and item(id) then qty[id] = (qty[id] or 0) + slotCount(bag, slot) end
    end
  end
  for _, info in ipairs(state.owned or {}) do
    local id = info.itemKey and info.itemKey.itemID
    if id and item(id) then qty[id] = (qty[id] or 0) + (info.quantity or 1) end
  end
  local dep = 0
  for id, n in pairs(qty) do dep = dep + AHAdvisor_Deposit(id, 24, n) end
  local fixed = (DB and DB.reserve) or RESERVE_DEFAULT
  reserveCache = { t = now, v = math.max(fixed, dep) }
  return reserveCache.v
end

-- peníze, které smí jít na nákup (nad rezervou)
function AHAdvisor_Spendable()
  return math.max(0, (GetMoney() or 0) - AHAdvisor_Reserve())
end

-- ===== evidence =====

local function ledgerAdd(kind, itemID, qty, unit, hours)
  DB.ledger = DB.ledger or {}
  -- hours = délka aukce u vystavení (od 29.11.)
  local e = { t = date("%Y-%m-%d %H:%M"), day = today(), kind = kind, itemID = itemID, qty = qty, unit = unit, hours = hours }
  -- jméno k číslu: pošta zná jen jméno, podle něj se pak prodej spáruje s nákupem (od 30.11.)
  if itemID then
    local ok, n = pcall(function()
      return (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(itemID)) or (GetItemInfo and GetItemInfo(itemID))
    end)
    if ok and type(n) == "string" and n ~= "" then e.name = n end
  end
  table.insert(DB.ledger, e)
  -- potvrzený nákup -> na chvíli oznámení nahoře (AHAdvisor_Toast, 2.12.)
  if (kind == "buy" or kind == "matbuy") and AHAdvisor_Toast and qty and unit then
    pcall(AHAdvisor_Toast, itemID, string.format("Koupeno: |cffffffff%d×|r %s za |cffffffff%s|r  |cffaaaaaa(%s/ks)|r",
      qty, e.name or ("item " .. tostring(itemID)), money(qty * unit), money(unit)))
  end
  return e
end

-- oznámení (toast) nahoře uprostřed obrazovky: ikonka + text, ~4 s, pak plynule zmizí. Další oznámení
-- předchozí nahradí a čas se počítá znovu. Jen zobrazení, nic neklikne.
local toast
function AHAdvisor_Toast(itemID, text)
  if not toast then
    toast = CreateFrame("Frame", "AHAdvisorToast", UIParent)
    toast:SetSize(620, 54)
    toast:SetPoint("TOP", UIParent, "TOP", 0, -110)
    toast:SetFrameStrata("TOOLTIP")       -- nad panelem addonu (HIGH)
    local bg = toast:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.07, 0.92)
    local edge = toast:CreateTexture(nil, "BORDER")
    edge:SetPoint("BOTTOMLEFT"); edge:SetPoint("BOTTOMRIGHT"); edge:SetHeight(3)
    edge:SetColorTexture(1, 0.82, 0, 0.9)  -- zlatý proužek dole
    toast.icon = toast:CreateTexture(nil, "ARTWORK")
    toast.icon:SetSize(40, 40)
    toast.icon:SetPoint("LEFT", 8, 0)
    toast.text = toast:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
    toast.text:SetPoint("LEFT", toast.icon, "RIGHT", 10, 0)
    toast.text:SetPoint("RIGHT", -10, 0)
    toast.text:SetJustifyH("LEFT")
    toast:Hide()
  end
  local icon
  if itemID and C_Item and C_Item.GetItemIconByID then icon = C_Item.GetItemIconByID(itemID) end
  toast.icon:SetTexture(icon or 134400)
  toast.text:SetText(tx(text))
  toast:SetAlpha(1)
  toast:Show()
  if PlaySound and SOUNDKIT and SOUNDKIT.LOOT_WINDOW_COIN_SOUND then pcall(PlaySound, SOUNDKIT.LOOT_WINDOW_COIN_SOUND) end
  local token = {}
  toast.token = token
  if not (C_Timer and C_Timer.After) then return end
  -- 2.12.: déle (dřív 3,5 s – „snad na vteřinu“): 7 s naplno, pak ~1,5 s mizí
  C_Timer.After(7, function()
    -- zmizet postupně (pokud mezitím nepřišlo další oznámení)
    local a = 1
    local function step()
      if toast.token ~= token then return end
      a = a - 0.1
      if a <= 0 then toast:Hide() return end
      toast:SetAlpha(a)
      C_Timer.After(0.15, step)
    end
    step()
  end)
end

-- vystavení potvrzeno: zapsat do deníku a ověřit zálohu – dep = kolik addon ukazoval, paid = o kolik
-- ubylo zlata (změřeno 1 s po potvrzení, aby hra stihla peníze odečíst). Nesedí-li to, napíše do chatu.
function AHAdvisor_PostConfirmed(p)
  local e = ledgerAdd("post", p.itemID, p.qty, p.price, p.hours)
  e.dep = p.dep
  -- další item připravit (cena), ať další klik rovnou vystaví
  if AHAdvisor_SellNext and C_Timer and C_Timer.After then
    C_Timer.After(0.3, function() pcall(AHAdvisor_SellNext, p.itemID) end)
  end
  -- 4.12.: další vystavení během měření -> neplatí (Magic Resistance Potion „178c“ = 8c + záloha Stringy Wolf
  -- Meat hned po ní); kusové věci = víc aukcí, hra je zakládá postupně -> měřit později (3× Garb za 1 s jen 2/3)
  state.postSeq = (state.postSeq or 0) + 1
  local seq = state.postSeq
  local isItem = DB.kinds and DB.kinds[p.itemID] == "item"
  local wait = (isItem and (p.qty or 1) > 1) and math.min(8, 1 + 0.6 * p.qty) or 1
  local function measure()
    if not p.money0 or state.postSeq ~= seq then return end
    local paid = p.money0 - (GetMoney() or 0)
    if paid < 0 then return end   -- mezitím přišly peníze (pošta) – měření neplatí
    e.paid = paid
    if p.dep and math.abs(paid - p.dep) > math.max(1, p.dep * 0.02) then
      P(string.format("Záloha nesedí: addon ukazoval %s, hra strhla %s (%d ks na %d h). Zapsáno do deníku.",
        money(p.dep), money(paid), p.qty, p.hours or 0))
    end
  end
  if C_Timer and C_Timer.After then C_Timer.After(wait, measure) else measure() end
end

local function spentToday()
  local s = 0
  for _, e in ipairs(DB.ledger or {}) do
    if e.day == today() and e.kind == "buy" then s = s + e.qty * e.unit end
  end
  return s
end

-- dnes koupené kusy po itemech: jeden průchod deníkem, znovu až po novém záznamu / jiném dni
-- (3.12.: dřív průchod celým deníkem + date() u každého záznamu pro každý item zvlášť – sekalo UI)
local boughtCache = {}
local function boughtToday(itemID)
  local ledger = DB.ledger or {}
  local d = today()
  if boughtCache.n ~= #ledger or boughtCache.day ~= d or boughtCache.ledger ~= ledger then
    local by = {}
    for _, e in ipairs(ledger) do
      if e.day == d and e.kind == "buy" and e.itemID then by[e.itemID] = (by[e.itemID] or 0) + (e.qty or 0) end
    end
    boughtCache = { n = #ledger, day = d, ledger = ledger, by = by }
  end
  return boughtCache.by[itemID] or 0
end
-- po opravě záznamů deníku na místě (délka se nemění) přepočítat
function AHAdvisor_BoughtFlush() boughtCache = {} end

-- poslední nákupní cena: z aukce („buy“) i od obchodníka („vbuy“, 3.12.); 2. hodnota = druh nákupu
local function lastBuyPrice(itemID)
  local ledger = DB.ledger or {}
  for i = #ledger, 1, -1 do
    local e = ledger[i]
    if (e.kind == "buy" or e.kind == "vbuy") and e.itemID == itemID then return e.unit, e.kind end
  end
  return nil
end

-- řádek „V Prodeji chybí: …“ (naplní sellList), nil = nic nechybí
function AHAdvisor_SellHiddenLine()
  local h = state.sellHidden
  local out = {}
  if h and #h > 0 then
    out[#out + 1] = "|cffff9933V Prodeji chybí:|r " .. table.concat(h, ", ", 1, math.min(#h, 4)) .. (#h > 4 and " …" or "")
  end
  -- 3.12.: vyrobené věci na jiné mé postavě (vyrábí druid, prodává paladin) – Prodej vidí jen tenhle bag
  local alt = AHAdvisor_MadeOnAlts()
  if alt then out[#out + 1] = "|cff66ccffVyrobené na jiné postavě:|r " .. alt .. " |cff999999– pošli poštou (Pošta: vyrobené na prodej)|r" end
  return #out > 0 and table.concat(out, "\n") or nil
end

-- „Dark Leather Boots 5 (Druid), …“ podle bagů jiných postav (modul Pošta), nil = nic
function AHAdvisor_MadeOnAlts()
  if not (FHMail and FHMail.Alts) then return nil end
  local parts = {}
  for _, a in ipairs(FHMail.Alts()) do
    for id, n in pairs(a.c.bags or {}) do
      if AHAdvisor_MadeCost(id) then
        local it = item(id)
        local nm = (it and it.name) or (GetItemInfo and GetItemInfo(id)) or tostring(id)
        parts[#parts + 1] = string.format("%s %d (%s)", nm, n, a.c.name or "?")
      end
    end
  end
  if #parts == 0 then return nil end
  table.sort(parts)
  return table.concat(parts, ", ", 1, math.min(#parts, 4)) .. (#parts > 4 and " …" or "")
end

-- ===== deník výroby (3.12.) =====
-- modul Profese zapíše každý vyrobený kus: kind = "craft", unit = cena materiálu na 1 výrobek (v době výroby).
-- Stejný item za stejnou cenu týž den se sčítá do jednoho záznamu (výroba 20× = 1 řádek, ne 20).
function AHAdvisor_LogCraft(itemID, qty, unit)
  if not (DB and itemID and qty and qty > 0) then return end
  local L = DB.ledger
  local e = L and L[#L]
  if e and e.kind == "craft" and e.itemID == itemID and e.day == today() and e.unit == unit then
    e.qty = e.qty + qty
    return e
  end
  return ledgerAdd("craft", itemID, qty, unit)
end

-- za kolik jsem item naposled vyrobil (cena materiálu / ks), nil = nevyráběl jsem
function AHAdvisor_MadeCost(itemID)
  local ledger = (DB and DB.ledger) or {}
  for i = #ledger, 1, -1 do
    local e = ledger[i]
    if e.kind == "craft" and e.itemID == itemID then return e.unit end
  end
  return nil
end

-- 4.12.: je výhodnější prodat u obchodníka? Obchodník platí výkupní cenu hned a jistě; aukce dá cenu
-- po 5% poplatku a když se neprodá, propadne záloha (šance podle minulých dnů sold/days, neznámo = 70 %).
-- Vrací true/false, výkupní cena/ks, čistě z aukce/ks.
function AHAdvisor_VendorBetter(id, price, depUnit, sold, days)
  local vendor = select(11, GetItemInfo(id))
  if type(vendor) ~= "number" or vendor <= 0 or not price then return false end
  local chance = (days and days > 0) and (sold or 0) / days or 0.7
  local net = price * (1 - (DATA.cut or 0.05)) - (depUnit or 0) * (1 - chance)
  return vendor >= net, vendor, net
end

local function itemName(id)
  local it = item(id)
  return (it and it.name) or (GetItemInfo and GetItemInfo(id)) or tostring(id)
end

-- nákup jednotlivé aukce (tlačítkem v addonu i v herním okně aukce): do deníku až když item
-- dorazí do bagu (aukci mohl koupit někdo jiný dřív); stejná aukce se nezapíše dvakrát.
-- Kus z aukce = 1 ks za celou cenu (pole quantity na Forever nesedí, viz ITEM_SEARCH_RESULTS_UPDATED).
function AHAdvisor_TrackItemBuy(auctionID, bid, id)
  if not auctionID or type(bid) ~= "number" or bid <= 0 then return end
  state.itemBuys = state.itemBuys or {}
  for _, p in ipairs(state.itemBuys) do
    if p.auctionID == auctionID then return end
  end
  if not id then
    for rid, r in pairs(state.results or {}) do
      for _, row in ipairs((r and r.rows) or {}) do
        if row.auctionID == auctionID then id = rid break end
      end
      if id then break end
    end
  end
  if not id and C_AuctionHouse and C_AuctionHouse.GetAuctionInfoByID then
    local ok, info = pcall(C_AuctionHouse.GetAuctionInfoByID, auctionID)
    id = ok and type(info) == "table" and info.itemKey and info.itemKey.itemID or nil
  end
  if not id then return end
  local pend = { id = id, qty = 1, unit = bid, auctionID = auctionID, before = bagScan(id), t = GetTime(),
                 -- materiál na profese (záložka Profese): do deníku jako „matbuy“, ne jako nákup na přeprodej
                 kind = (state.profAuction == auctionID) and "matbuy" or nil }
  table.insert(state.itemBuys, pend)
  if C_Timer and C_Timer.After then
    C_Timer.After(60, function()
      for i, p in ipairs(state.itemBuys or {}) do
        if p == pend then
          table.remove(state.itemBuys, i)
          state.status = "Nákup " .. itemName(id) .. " se nejspíš nepovedl (item nedorazil) – nic se nezapsalo."
          P(state.status)
          if state.open then AHAdvisor_Refresh() end
          break
        end
      end
    end)
  end
end

-- server potvrdil nákup kusové aukce (AUCTION_HOUSE_PURCHASE_COMPLETED / oznámení „vyhráno“ / systémová
-- zpráva „You won an auction for X“) -> zapsat hned, nečekat na bag (kus může přijít i poštou).
-- auctionID nebo id itemu (ze zprávy podle názvu); vrací true, když něco zapsal.
function AHAdvisor_ConfirmItemBuy(auctionID, itemID)
  for i, p in ipairs(state.itemBuys or {}) do
    if (auctionID and p.auctionID == auctionID) or (not auctionID and itemID and p.id == itemID) then
      table.remove(state.itemBuys, i)
      ledgerAdd(p.kind or "buy", p.id, p.qty, p.unit)
      pcall(AHAdvisor_TransitAdd, p.id, p.qty)   -- jde poštou (kdyby rovnou do bagu, odečte se podle bagu)
      state.status = string.format("Koupeno %d ks %s za %s/ks (potvrzeno serverem).", p.qty, itemName(p.id), money(p.unit))
      return true
    end
  end
  return false
end

-- zrušení vlastní aukce (tlačítkem v „Moje aukce“ i v herním okně): zapamatovat, zapsat až po potvrzení
-- (AUCTION_CANCELED, nebo aukce zmizí ze seznamu tvých aukcí)
function AHAdvisor_TrackCancel(auctionID)
  if not auctionID then return end
  state.cancels = state.cancels or {}
  for _, c in ipairs(state.cancels) do
    if c.auctionID == auctionID then return end
  end
  for _, info in ipairs(state.owned or {}) do
    if info.auctionID == auctionID then
      table.insert(state.cancels, { auctionID = auctionID, id = info.itemKey and info.itemKey.itemID,
        qty = info.quantity or 1, t = GetTime() })
      return
    end
  end
end

function AHAdvisor_ConfirmCancel(auctionID)
  for i, c in ipairs(state.cancels or {}) do
    if c.auctionID == auctionID then
      table.remove(state.cancels, i)
      if c.id then ledgerAdd("cancel", c.id, c.qty) end
      P(string.format("aukce zrušena: %d× %s (záloha propadla, item přijde poštou)", c.qty, c.id and itemName(c.id) or "?"))
      return true
    end
  end
  return false
end

-- hlídání nákupů z herního okna aukce (jen čte, nic neklikne): PlaceBid = kus z aukce,
-- Start/ConfirmCommoditiesPurchase = komodita (cena přijde v COMMODITY_PRICE_UPDATED -> state.quote)
function AHAdvisor_HookPurchases()
  if state.hooked or not hooksecurefunc or not C_AuctionHouse then return end
  state.hooked = true
  if AHAdvisor_HookTrail then pcall(AHAdvisor_HookTrail) end   -- stopa akcí pro deník chyb (konec souboru)
  if C_AuctionHouse.PlaceBid then
    hooksecurefunc(C_AuctionHouse, "PlaceBid", function(auctionID, bid)
      pcall(AHAdvisor_TrackItemBuy, auctionID, bid)
    end)
  end
  if C_AuctionHouse.CancelAuction then
    hooksecurefunc(C_AuctionHouse, "CancelAuction", function(auctionID)
      pcall(AHAdvisor_TrackCancel, auctionID)
    end)
  end
  if C_AuctionHouse.StartCommoditiesPurchase then
    hooksecurefunc(C_AuctionHouse, "StartCommoditiesPurchase", function(id, qty)
      state.quote = { itemID = id, qty = qty }
    end)
  end
  if C_AuctionHouse.ConfirmCommoditiesPurchase then
    hooksecurefunc(C_AuctionHouse, "ConfirmCommoditiesPurchase", function(id, qty)
      local q = state.quote
      if not state.buying and q and q.itemID == id and q.total then
        state.buying = { itemID = id, qty = q.qty, unit = q.total / math.max(1, q.qty), total = q.total }
      end
    end)
  end
end

-- ===== prodeje z pošty =====
-- Při otevření schránky projde zprávy z aukce: „Auction successful: X“ (prodej, kolik přišlo peněz)
-- a „Auction expired: X“ (neprodáno, záloha propadla). Poštu nevybírá, jména kupujících neukládá.

local function subjectPattern(fmt)
  local p = fmt:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
  -- „%s“ z herního textu (např. „Auction successful: %s“) -> zachytit název itemu
  -- (dřív tu bylo „%%%%s“, které hledalo „%%s“, takže se žádná zpráva nikdy nenašla)
  p = p:gsub("%%s", "(.+)")
  return "^" .. p .. "$"
end

local function nameToID(name)
  for id, it in pairs(DATA.items or {}) do
    if it.name == name then return id end
  end
  for id, it in pairs(DATA.sell or {}) do
    if it.name == name then return id end
  end
  -- item mimo plán: zkusit herní cache (prodané/koupené itemy v ní obvykle jsou)
  if GetItemInfo then
    local ok, _, link = pcall(GetItemInfo, name)
    local id = ok and link and tonumber(link:match("item:(%d+)"))
    if id then return id end
  end
  -- item mimo plán a mimo cache: jméno zapsané u vlastního nákupu/vystavení v deníku
  for i = #(DB.ledger or {}), 1, -1 do
    local e = DB.ledger[i]
    if e.itemID and e.name == name then return e.itemID end
  end
  return nil
end

local function scanMail()
  if not DB or not GetInboxNumItems then return end
  DB.seenMail = DB.seenMail or {}
  local soldPat = AUCTION_SOLD_MAIL_SUBJECT and subjectPattern(AUCTION_SOLD_MAIL_SUBJECT)
  local expPat = AUCTION_EXPIRED_MAIL_SUBJECT and subjectPattern(AUCTION_EXPIRED_MAIL_SUBJECT)
  local nowBucket = math.floor(time() / 3600)
  local occurrences, added = {}, 0
  for i = 1, (GetInboxNumItems() or 0) do
    local _, _, _, subject, money, _, daysLeft = GetInboxHeaderInfo(i)
    local kind, name
    if subject and soldPat then name = subject:match(soldPat); if name then kind = "sale" end end
    if subject and not kind and expPat then name = subject:match(expPat); if name then kind = "expired" end end
    if kind and daysLeft then
      -- počet kusů je v předmětu: „Auction successful: Sealed Artisan's Writ (4)“ (bez závorky = 1 ks)
      local subjQty = tonumber(name:match("%((%d+)%)$")) or 1
      name = name:gsub("%s*%(%d+%)$", "")
      -- čas odeslání zprávy (po hodinách) – stálý, i když daysLeft ubývá
      local bucket = math.floor((time() - (30 - daysLeft) * 86400) / 3600)
      local qty, gross, deposit, cut
      if kind == "sale" then
        local ok, invType, _, _, bid, _, dep, consignment, _, _, _, count = pcall(GetInboxInvoiceInfo, i)
        if ok and invType == "seller" then gross, deposit, cut = bid, dep, consignment end
        -- počet z invoice na Forever nesedí (u 4 writů vrátil 8) -> brát počet z předmětu zprávy
        qty = subjQty
      else
        local ok, _, _, _, count = pcall(GetInboxItem, i, 1)
        qty = (ok and count) or subjQty
      end
      -- podpis bez „money“: po vybrání peněz zůstane zpráva s money = 0 a nesmí se zapsat znovu
      local sig = table.concat({ kind, name, gross or 0, qty or 0 }, "|")
      occurrences[sig] = (occurrences[sig] or 0) + 1
      local key = sig .. "#" .. occurrences[sig]
      local seen = false
      for b = bucket - 1, bucket + 1 do
        if DB.seenMail[key .. "@" .. b] then seen = true end
      end
      -- pojistka: stejný prodej (název + hrubá částka + hodina) už v deníku je
      if not seen and kind == "sale" and gross then
        local t = date("%Y-%m-%d %H:%M", bucket * 3600)
        for _, e in ipairs(DB.ledger or {}) do
          if e.kind == "sale" and e.name == name and e.gross == gross and e.t == t then seen = true break end
        end
      end
      if not seen then
        DB.seenMail[key .. "@" .. bucket] = nowBucket
        DB.ledger = DB.ledger or {}
        table.insert(DB.ledger, {
          t = date("%Y-%m-%d %H:%M", bucket * 3600), day = date("%Y-%m-%d", bucket * 3600),
          kind = kind, itemID = nameToID(name), name = name, qty = qty,
          money = (kind == "sale") and money or 0, gross = gross, cut = cut, deposit = deposit,
        })
        added = added + 1
      end
    end
  end
  -- staré značky zahodit (zprávy z aukce v poště stejně vydrží max. 30 dní)
  for k, b in pairs(DB.seenMail) do
    if type(b) ~= "number" or b < nowBucket - 40 * 24 then DB.seenMail[k] = nil end
  end
  if added > 0 then P(string.format("zapsáno %d nových zpráv z aukce (prodeje / neprodané).", added)) end
end

-- systémová zpráva o vyhrané aukci („You won an auction for %s“) -> potvrdit čekající nákup podle názvu
function AHAdvisor_OnSystemMsg(msg)
  if type(msg) ~= "string" or not (state.itemBuys and state.itemBuys[1]) or not ERR_AUCTION_WON_S then return end
  local name = msg:match(subjectPattern(ERR_AUCTION_WON_S))
  if not name then return end
  name = name:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("^%[", ""):gsub("%]$", "")
  for _, p in ipairs(state.itemBuys) do
    if itemName(p.id) == name then return AHAdvisor_ConfirmItemBuy(nil, p.id) end
  end
end

-- pozorování trhu pro advise.py (bez jmen prodejců)
local function observe(itemID, rows)
  local minUnit, qty = nil, 0
  for _, r in ipairs(rows) do
    if not r.mine then
      qty = qty + r.qty
      if not minUnit or r.unit < minUnit then minUnit = r.unit end
    end
  end
  DB.obs = DB.obs or {}
  table.insert(DB.obs, { t = date("%Y-%m-%d %H:%M"), itemID = itemID, min = minUnit or 0, qty = qty })
  while #DB.obs > 2000 do table.remove(DB.obs, 1) end
end

-- ===== výpočty =====

local function freshResults(id)
  local r = state.results[id]
  if r and GetTime() - r.t <= RESULTS_MAX_AGE then return r end
  return nil
end
-- klik na řádek / výběr: znovu hledat podle času SKUTEČNÉHO hledání (r.scanT). r.t posouvá dopředu i
-- „přehled beze změny“ při Obnovit ceny – item, který chceš koupit, má mít vždy čerstvé nabídky (2.12.)
function AHAdvisor_SearchedRecently(id)
  local r = state.results[id]
  return r ~= nil and GetTime() - (r.scanT or r.t) <= RESULTS_MAX_AGE
end

-- kolik CIZÍCH kusů je na aukci za stejnou nebo nižší cenu než price = prodají se dřív než tvoje
-- (aukce prodává od nejlevnější, při stejné ceně starší dřív). nil = bez čerstvých výsledků hledání.
local function unitsAhead(id, price)
  local r = state.results[id]
  -- pro přehled stačí výsledky do 15 min (na nákup se berou jen čerstvé, viz freshResults)
  if not r or not price or GetTime() - r.t > 900 then return nil end
  local n = 0
  for _, x in ipairs(r.rows or {}) do
    if not x.mine and x.unit and x.unit <= price then n = n + math.max(0, (x.qty or 1) - (x.own or 0)) end
  end
  return n
end

-- kolik kusů a za kolik celkem by klik na KUP koupil: z čerstvých výsledků hledání přesně
-- (nejlevnější cizí nabídky do limitu), jinak odhad z nejnižší ceny. Vrací qty, total, exact.
local function buyEstimate(id, want)
  local it = item(id)
  local r = freshResults(id)
  if r and r.rows then
    local rows = {}
    for _, x in ipairs(r.rows) do
      if not x.mine and x.unit and x.unit <= it.buyLimit then rows[#rows + 1] = x end
    end
    table.sort(rows, function(p, q) return p.unit < q.unit end)
    local qty, total = 0, 0
    local money = AHAdvisor_Spendable()
    for _, x in ipairs(rows) do
      if qty >= want then break end
      local take = math.min(x.qty or 1, want - qty)
      -- nekoupit víc, než na kolik máš peníze
      take = math.min(take, math.floor((money - total) / math.max(1, x.unit)))
      if r.kind == "item" then
        -- jednotlivou aukci nejde koupit napůl: buď celá (vejde se do počtu i peněz), nebo přeskočit
        if take >= (x.qty or 1) then qty, total = qty + take, total + take * x.unit end
      elseif take > 0 then
        qty, total = qty + take, total + take * x.unit
      end
    end
    return qty, total, true
  end
  local m = state.market[id]
  if m and m.min and not m.approx and m.min <= it.buyLimit then return want, want * m.min, false end
  return 0, 0, false
end

local function lowestOther(rows)
  local low
  for _, r in ipairs(rows) do
    if not r.mine and (not low or r.unit < low) then low = r.unit end
  end
  return low
end

local function underLimit(id, rows)
  local it = item(id)
  local qty, cost = 0, 0
  for _, r in ipairs(rows) do
    if not r.mine and r.unit <= it.buyLimit then
      qty = qty + r.qty
      cost = cost + r.qty * r.unit
    end
  end
  return qty, cost
end

local function wantUnits(id)
  local it = item(id)
  -- kolik koupit: na kolik máš peníze, ale nejvýš kolik trh za kolečko unese (maxUnits)
  -- podle skutečné nejnižší ceny (ne limitu), přesný počet pak hlídá buyEstimate
  local byMoney = math.floor(AHAdvisor_Spendable() / effPrice(id, it))
  local cap = it.maxUnits or it.units or 0
  local want = math.min(byMoney, cap - boughtToday(id))
  -- item z plánu: nekoupit víc, než mu plán přidělil (peníze jsou rozdělené i na další itemy)
  local p = currentPlan and currentPlan()[id]
  if p then want = math.min(want, p) end
  local slow = AHAdvisor_SlowCap(id, it)
  if slow then want = math.min(want, slow) end
  return math.max(0, math.min(want, byMoney))
end

-- 4.12.: pomalý item (it.slow: delší fronta kvůli levné záloze) – nejvýš 25 % peněz, se kterými počítáš
-- (máš + v poště + prodáno, AHAdvisor_BuyMoney), i s tím, co jsi do něj dnes už dal. nil = bez omezení
AHAdvisor_SLOW_SHARE = 0.25
function AHAdvisor_SlowCap(id, it)
  if not (it and it.slow) then return nil end
  local price = effPrice(id, it)
  local budget = AHAdvisor_SLOW_SHARE * AHAdvisor_BuyMoney() - boughtToday(id) * price
  return math.max(0, math.floor(budget / price))
end

-- vlastní plán podle peněz, které máš TEĎ (žádný přepočet na PC): itemy s Vyšlo >= hranice,
-- seřazené podle výnosu (marže × úspěšnost); každému tolik kusů, kolik trh unese, dokud peníze stačí
-- kolik kusů daného itemu máš právě vystaveno (neprodané aukce) a za kolik
-- (u hromadného zboží vrací hra cenu za kus)
local function onAuction(id)
  local qty, price = 0, nil
  for _, info in ipairs(state.owned or {}) do
    local sold = (info.status == 1) or (Enum and Enum.AuctionStatus and info.status == Enum.AuctionStatus.Sold)
    if not sold and info.itemKey and info.itemKey.itemID == id then
      qty = qty + (info.quantity or 1)
      price = price or info.buyoutAmount or info.bidAmount
    end
  end
  return qty, price
end

-- item už máš vystavený nebo v bagu (čeká na vystavení) -> další nekupovat, dokud se neprodá
local function alreadyHave(id)
  return onAuction(id) > 0 or bagScan(id) > 0
end

local planCache = { t = -1 }
currentPlan = function()
  local now = GetTime()
  if planCache.t >= 0 and now - planCache.t < 2 then return planCache.plan end
  local minHit = (DB and DB.minHit) or 0.7
  local ids = {}
  for id, it in pairs(DATA.items or {}) do
    if (it.hit or 0) >= minHit - 1e-9 and worthIt(it) and not alreadyHave(id) then ids[#ids + 1] = id end
  end
  table.sort(ids)   -- stálé pořadí (při shodě výnosu nerozhoduje náhoda z pairs)
  -- Rozdělení peněz po dávkách: vždy se přidá dávka itemu, jehož DALŠÍ kusy mají nejlepší
  -- očekávaný výnos na vložený měďák. Šance, že se další kus prodá = jistota × (1 − kolik už
  -- kupuješ / kolik trh za cílovou cenu unese), takže velké množství jedné věci se nevyplatí
  -- a peníze se rozloží. Neprodaný kus stojí zálohu. Navíc max PLAN_SHARE peněz na jeden item.
  local money = AHAdvisor_Spendable()
  local left, plan, spent = money, {}, {}
  local info = {}
  for _, id in ipairs(ids) do
    local it = DATA.items[id]
    local o = planOption(it) or {}
    info[id] = {
      it = it, price = math.max(1, it.buyLimit), net = netPerUnit(it),
      dep = depPerUnit(it),
      max = math.max(1, it.maxUnits or it.units or 1), had = boughtToday(id),
    }
  end
  while true do
    local bestId, bestV, bestStep
    for _, id in ipairs(ids) do
      local x = info[id]
      local n = plan[id] or 0
      local k = x.had + n                                    -- kolik kusů už dnes máš / kupuješ
      local step = math.min(math.max(1, math.ceil(x.max / 8)), x.max - k, math.floor(left / x.price))
      local byShare = math.floor((PLAN_SHARE * money - (spent[id] or 0)) / x.price)
      -- 1 kus dražší věci smí, i když přesáhne podíl – ale max za polovinu peněz
      if n == 0 and x.price <= 0.5 * money then byShare = math.max(1, byShare) end
      step = math.min(step, byShare)
      if step > 0 then
        local p = (x.it.hit or 0) * (1 - (k + step / 2) / x.max)
        local v = (p * x.net - (1 - p) * x.dep) / x.price
        if v >= PLAN_MIN_EV and (not bestV or v > bestV) then bestId, bestV, bestStep = id, v, step end
      end
    end
    if not bestId then break end
    plan[bestId] = (plan[bestId] or 0) + bestStep
    spent[bestId] = (spent[bestId] or 0) + bestStep * info[bestId].price
    left = left - bestStep * info[bestId].price
  end
  -- položky, které celkem vydělají jen pár měďáků, z plánu vyhodit
  for id, n in pairs(plan) do
    if n * info[id].net < MIN_PLAN_PROFIT then plan[id] = nil end
  end
  planCache = { t = now, plan = plan }
  return plan
end

local function inPlan(id)
  return currentPlan()[id] ~= nil
end

-- kolik kusů opravdu koupit: podle plánu (peníze, co trh unese), a když známe aktuální nabídky,
-- tak jen kolik je jich teď pod limitem
local function plannedUnits(id)
  local it = item(id)
  local n = currentPlan()[id] or unitsPossible(it, id)
  if n > 0 and freshResults(id) then n = (buyEstimate(id, n)) end
  return n
end

-- proč kupuješ zrovna tolik kusů (3.12., detail u nákupu): kolik je teď pod limitem a co počet omezuje –
-- trh (kolik se za cílovou cenu prodá), plán (peníze rozdělené i na další itemy), peníze nebo denní maximum;
-- k tomu úprava podle tvých prodejů (qtyScale z advise.py: rychle prodávané ×1,5, propadající ×0,5)
function AHAdvisor_QtyWhy(id, short)
  local it = item(id)
  if not it then return nil end
  local want = wantUnits(id)
  local cap = it.maxUnits or it.units or 0
  local done = boughtToday(id)
  local byMoney = math.floor(AHAdvisor_Spendable() / math.max(1, effPrice(id, it)))
  local plan = currentPlan and currentPlan()[id]
  local reason
  local slow = AHAdvisor_SlowCap(id, it)
  if slow and slow < math.min(byMoney, cap - done, plan or math.huge) then
    reason = string.format("pomalý item – nejvýš %d %% tvých peněz (%s z %s)%s",
      AHAdvisor_SLOW_SHARE * 100, money(math.floor(AHAdvisor_SLOW_SHARE * AHAdvisor_BuyMoney())), money(AHAdvisor_BuyMoney()),
      done > 0 and string.format(", dnes už koupeno %d", done) or "")
  elseif plan and plan < math.min(byMoney, cap - done) then
    reason = string.format("plán mu dal %d ks (peníze jsou rozdělené i na další itemy)", plan)
  elseif cap - done <= byMoney then
    reason = string.format("za cílovou cenu se prodá ~%s ks/den, trh unese ~%d ks za kolečko%s",
      it.spd and tostring(math.floor(it.spd + 0.5)) or "?", cap,
      done > 0 and string.format(" (dnes už koupeno %d)", done) or "")
  else
    reason = string.format("na víc nemáš peníze (stačí na %d ks)", math.max(0, byMoney))
  end
  local s = string.format("|cffffd200Proč %d ks:|r %s", want, reason)
  local fr = freshResults(id)
  if fr then
    local uq, uc = underLimit(id, fr.rows)
    if uq > 0 then
      s = s .. string.format("  ·  pod limitem je teď %d ks (Ø %s)", uq, money(uc / uq))
      if uq > want then
        s = s .. string.format(" – zbylých %d by se za cílovou cenu nestihlo prodat", uq - want)
      end
    end
  else
    s = s .. "  ·  |cff888888kolik je pod limitem: klikni na řádek|r"
  end
  -- zjednodušený detail (Deck): jeden řádek, úprava podle tvých prodejů jen krátce
  if short then
    if it.qtyScale and it.qtyScale ~= 1 then
      s = s .. string.format("  ·  ×%.1f (%s)", it.qtyScale, it.qtyScale > 1 and "rychle se ti prodává" or "minule propadalo")
    end
    return s
  end
  if it.qtyScale and it.qtyScale > 1 then
    s = s .. string.format("\n|cff40ff40Počet ×%.1f:|r prodával se ti rychle (%s/%s ks prodáno, medián %s h, nic nepropadlo)",
      it.qtyScale, it.mySold or "?", it.myBought or "?", it.myMedH or "?")
  elseif it.qtyScale and it.qtyScale < 1 then
    s = s .. string.format("\n|cffff9933Počet ×%.1f:|r minule se ti prodával pomalu (propadlo %s× z %s koupených, medián %s h)",
      it.qtyScale, it.myExp or "?", it.myBought or "?", it.myMedH or "–")
  end
  return s
end

-- „Zisk celkem“ = zisk za ty kusy, když se všechny prodají za cílovou cenu
expectedTotal = function(it, id)
  -- s čerstvými nabídkami skutečný zisk (AHAdvisor_RealNet, definováno níž), jinak odhad z historie
  return plannedUnits(id) * (AHAdvisor_RealNet(id) or netPerUnit(it))
end

-- délka aukce pro prodej: zvolená tlačítkem Délka, jinak doporučená z plánu
local function sellDuration(it)
  state.sellDurs = state.sellDurs or {}
  return state.sellDurs[it] or it.duration
end

-- cílová cena pro danou délku (z options); když pro ni PC nic nespočítalo (2h se už nepočítá),
-- vezme nejbližší délku, při shodě kratší (opatrnější cena); bez options cíl plánu
local function targetFor(it, dur)
  local best, bestDiff
  for _, o in ipairs(it.options or {}) do
    if o.sell and o.duration then
      local diff = math.abs(o.duration - dur) + (o.duration > dur and 0.5 or 0)
      if not bestDiff or diff < bestDiff then best, bestDiff = o.sell, diff end
    end
  end
  return best or it.sellTarget
end

-- cena podle fronty před tebou: nejvyšší cena (nejvýš cíl), při které se cizí kusy před tebou
-- stihnou prodat během aukce. Prodeje za dobu aukce = it.spd (z PC, kusů/den) × délka, z toho jen
-- desetina (QUEUE_SHARE). Když je trh nad cílem, 1c pod nejlevnějšího. Vrací cena, před tebou, kapacita.
local QUEUE_SHARE = 0.1
local function queuePrice(id, rows)
  local it = item(id)
  local dur = sellDuration(it)
  local target = targetFor(it, dur)
  local low = lowestOther(rows or {})
  if not low then return target, 0, nil end                 -- nikdo jiný neprodává
  if low - 1 > target then return low - 1, 0, nil end       -- trh je nad cílem
  if not it.spd or it.spd <= 0 then return target, nil, nil end   -- bez odhadu prodejů: cíl
  -- zpětný test na hodinové historii (27.11., 868 itemů): fronta do ~10 % „prodáno“ z forever-ah
  -- za dobu aukce se v 8h/24h aukci stihne prodat v ~60–65 % případů; víc -> šance rychle padá
  -- (lidi během aukce pořád dovystavují a podstřelují)
  local cap = it.spd * dur / 24 * QUEUE_SHARE
  local levels = {}
  for _, r in ipairs(rows) do
    local q = math.max(0, (r.qty or 1) - (r.own or 0))
    if not r.mine and r.unit and q > 0 then levels[#levels + 1] = { unit = r.unit, qty = q } end
  end
  table.sort(levels, function(a, b) return a.unit < b.unit end)
  local price, ahead, cum = low - 1, 0, 0                   -- nejhůř 1c pod nejlevnějšího
  for _, lv in ipairs(levels) do
    if lv.unit - 1 > target then break end
    -- za lv.unit - 1 jsou před tebou všechny levnější nabídky (cum)
    if cum <= cap and lv.unit - 1 >= price then price, ahead = lv.unit - 1, cum end
    cum = cum + lv.qty
    if cum > cap then break end
  end
  if cum <= cap and target > price then price, ahead = target, cum end   -- vše pod cílem se stihne prodat
  return price, ahead, cap
end

-- průměrná nákupní cena z deníku (vážená počtem kusů), nil = nákup v deníku není
local function avgBuy(id)
  local q, c = 0, 0
  for _, e in ipairs(DB.ledger or {}) do
    if (e.kind == "buy" or e.kind == "vbuy") and e.itemID == id then q, c = q + (e.qty or 0), c + (e.qty or 0) * (e.unit or 0) end
  end
  return q > 0 and c / q or nil
end

-- vyrobené věci (4.12.): výrobní cena se bere jako nákupní, ale smí se prodat s mírnou ztrátou
-- (vyrábělo se hlavně na skill) – DB.craftLoss (Nastavení: Ztráta u vyrobených), výchozí 10 %; 1 = bez hranice
-- (bez top-level locals: Core.lua je na limitu 200 lokálních proměnných hlavní funkce)
function AHAdvisor_CraftLoss() return (DB and DB.craftLoss) or 0.10 end

-- nejnižší cena bez ztráty: nákupní cena + záloha, po 5% poplatku aukce (nil = nákup neznáme).
-- 2. hodnota: true = podle výrobní ceny (vyrobené, s povolenou ztrátou AHAdvisor_CraftLoss)
local function breakEven(id)
  local it = item(id)
  if not it then return nil end
  -- průměrná nákupní cena (vážená počtem kusů), ne jen poslední nákup
  local bought, crafted = avgBuy(id) or lastBuyPrice(id), nil
  if not bought then
    local mc = AHAdvisor_MadeCost(id)
    local tol = AHAdvisor_CraftLoss()
    if mc and tol < 1 then bought, crafted = mc * (1 - tol), true end
  end
  if not bought then return nil end
  local dep = math.ceil((it.depPerHour or 0) * sellDuration(it))
  return math.ceil((bought + dep) / (1 - (DATA.cut or 0.05))), crafted
end

-- cena vystavení: podle fronty, ale nikdy pod nákupní cenu (uživatel nechce prodávat se ztrátou;
-- 27.11. Deviate Scale: po podstřelení addon navrhl 1s39 při nákupu za 1s38 a 24h záloze 12c)
-- kam se v minulých dnech dostala nejnižší cena během aukce téhle délky vystavené v tuhle hodinu
-- (z PC: it.clr[délka][hodina+1], dosaženo aspoň ve 2/3 dnů a udrženo pár hodin); nil = neznámo
local function historyLevel(it, dur)
  local row = it and it.clr and it.clr[dur]
  local v = row and row[(tonumber(date("%H")) or 0) + 1]
  return (v and v > 0) and v or nil
end

-- řádek detailu, proč je cena vystavení nad cenou podle fronty (samostatně kvůli limitu 60 upvalues
-- v AHAdvisor_Refresh)
function AHAdvisor_SellWhy(id, dur, price, qp)
  local it = item(id)
  local hl = historyLevel(it, dur)
  local be, crafted = breakEven(id)
  local why
  if be and price == be and not (hl and hl - 1 >= be) and crafted then
    -- 4.12.: vyrobené – výrobní cena s povolenou ztrátou (Nastavení: Ztráta u vyrobených)
    why = string.format("|cffff9933drží výrobní cenu (vyrobeno za %s, nejvýš o %d %% níž), může se neprodat (podle fronty by šlo za %s)|r",
      money(AHAdvisor_MadeCost(id) or 0), math.floor(AHAdvisor_CraftLoss() * 100 + 0.5), money(qp))
  elseif be and price == be and not (hl and hl - 1 >= be) then
    why = string.format("|cffff9933drží tvou nákupní cenu, může se neprodat (podle fronty by šlo za %s)|r", money(qp))
  else
    why = string.format("|cff66ccffv minulých dnech se v tuhle dobu cena během %dh dostala aspoň na %s – proto ne níž (podle samotné fronty %s)|r",
      dur, money(hl or price), money(qp))
  end
  return string.format("|cffffd200Před tebou teď:|r %d ks  ·  %s", unitsAhead(id, price) or 0, why)
end

-- cena vystavení: podle fronty, ale ne pod úroveň z minulých dnů ve stejnou dobu (nejvýš cíl) –
-- jeden večerní podstřel nesmí stáhnout cenu, když se ráno běžně vykupuje – a nikdy pod nákupní cenu
-- VÝPRODEJ (29.11.: Deviate Scale, bedny Earthly Herbs a Sunscale Salmon visely dny nad trhem a zamykaly
-- skoro půlku peněz): od posledního prodeje se item vystavil aspoň ve 2 různých časech a aspoň jednou
-- prošel nebo byl zrušen -> prodat co nejdřív: 1c pod nejlevnější cizí nabídku, nejníž za nákupní cenu
-- (nákupní cena + záloha po poplatku, breakEven). Vrací počet vystavení od posledního prodeje, nebo nil.
function AHAdvisor_Clearance(id)
  local ledger = DB.ledger or {}
  local lastSale = ""
  for _, e in ipairs(ledger) do
    if e.itemID == id and e.kind == "sale" and (e.t or "") > lastSale then lastSale = e.t end
  end
  local posts, n, failed = {}, 0, false
  for _, e in ipairs(ledger) do
    if e.itemID == id and (e.t or "") > lastSale then
      if e.kind == "post" and not posts[e.t] then posts[e.t] = true; n = n + 1
      elseif e.kind == "expired" or e.kind == "cancel" then failed = true end
    end
  end
  return (n >= 2 and failed) and n or nil
end

local function sellPrice(id, rows, noBuyFloor)
  local price = queuePrice(id, rows)
  local it = item(id)
  local clear = not noBuyFloor and AHAdvisor_Clearance(id)
  -- u výprodeje se úroveň z minulých dnů nepoužije (právě ta držela cenu nad trhem)
  local hl = not clear and historyLevel(it, sellDuration(it))
  if clear then
    local low = lowestOther(rows or {})
    if low and low - 1 < price then price = low - 1 end
  end
  if hl then
    -- úroveň pro TEĎ (hodina vystavení) má přednost před cílem z plánu, který platí pro hodinu
    -- z plánu (např. 8h od 14 h chytí večerní propad, 8h od 23 h ranní nárůst); strop 1.5× nejvyšší
    -- cíl ze všech délek (cíl jedné délky platí jen pro hodinu z plánu)
    local topT = it.sellTarget or 0
    for _, o in ipairs(it.options or {}) do if (o.sell or 0) > topT then topT = o.sell end end
    local floorH = math.min(hl - 1, math.floor(1.5 * topT))
    if price < floorH then price = floorH end
  end
  local be = not noBuyFloor and breakEven(id)
  if be and price < be then price = be end
  -- minimum z plánu (it.sellFloor): pod něj nevystavovat, ale vystavit ZA něj (3.12.: dřív klik jen
  -- napsal „dnes neprodávat“ a vypadalo to, že tlačítko nefunguje); výprodej ho schválně ignoruje
  if not noBuyFloor and not clear and price < (it.sellFloor or 0) then price = it.sellFloor end
  -- „Dráž“ (nasbírané automaticky / klik na cenu): AHAdvisor_DrazPrice, nikdy níž než normální
  if not noBuyFloor and AHAdvisor_HighOn(id) then
    local hp = AHAdvisor_DrazPrice(id, sellDuration(it))
    if hp and hp > price then price = hp end
  end
  return price, lowestOther(rows or {})
end

-- skutečný čistý zisk/ks při nákupu TEĎ (29.11.: výnos při nákupu sliboval cíl z historie, při prodeji
-- pak addon podle fronty nabídl míň): koupíš nejlevnější cizí nabídky do limitu (buyEstimate) a hned
-- vystavíš za cenu, kterou by addon po nákupu nabídl (fronta bez koupených kusů, úroveň z historie,
-- nejvýš cíl) – bez pojistky „ne pod nákupní cenu“, ta by ztrátu zakryla. Vrací zisk/ks, cena
-- vystavení, nákupní cena/ks; nil = nejsou čerstvé nabídky z hledání nebo nejde nic koupit.
function AHAdvisor_RealNet(id)
  local it = item(id)
  -- nabídky se načtou samy po „Obnovit ceny“ (dohledávání itemů pod limitem, viz queueScan) nebo
  -- klikem na řádek; pro přehled stačí do 15 min jako u „Před tebou“ (nákup sám bere jen čerstvé)
  local r = it and state.results[id]
  if not r or not r.rows or GetTime() - r.t > 900 then return nil end
  local qty, total = buyEstimate(id, math.max(1, wantUnits(id)))
  if not qty or qty <= 0 then return nil end
  local sorted = {}
  for _, x in ipairs(r.rows) do if x.unit then sorted[#sorted + 1] = x end end
  table.sort(sorted, function(p, q) return p.unit < q.unit end)
  local left, rest = qty, {}
  for _, x in ipairs(sorted) do
    local q = x.qty or 1
    if not x.mine and left > 0 and x.unit <= it.buyLimit then
      -- aukci itemu jde koupit jen celou
      local take = (r.kind == "item" and q > left) and 0 or math.min(q, left)
      left, q = left - take, q - take
    end
    if q > 0 then rest[#rest + 1] = { unit = x.unit, qty = q, mine = x.mine, own = x.own } end
  end
  local price = sellPrice(id, rest, true)
  local unit = total / qty
  -- zisk při prodeji: záloha se vrátí (jako sloupec Zisk/ks v Prodeji)
  return price * (1 - (DATA.cut or 0.05)) - unit, price, unit
end

-- nákup teď by byl ztrátový: podle aktuálních nabídek po nákupu prodáš pod nákupní cenou (po poplatku
-- a záloze). Takový řádek nemá KUP ani „TEĎ“ (30.11.: Deviate Fish −34c/ks, Flash Powder −3c/ks měly KUP).
function AHAdvisor_Loss(id)
  local n = AHAdvisor_RealNet(id)
  return n ~= nil and n < 0
end

-- ===== akce =====

local function canQuery()
  if not state.open then
    state.status = "Otevři aukci."
    return false
  end
  if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
    state.status = "Aukce je zaneprázdněná, zkus to za chvilku."
    return false
  end
  return true
end

local function doSearch(id)
  if not id or not canQuery() then return end
  local key = C_AuctionHouse.MakeItemKey(id)
  local order = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
  C_AuctionHouse.SendSearchQuery(key, { { sortOrder = order, reverseSort = false } }, true)
  state.armed = nil
  state.status = "Hledám " .. (item(id).name or id) .. "…"
end

-- ===== dohledání přesných cen (jen čtení, jako „Obnovit ceny“) =====
-- Po přehledu cen se postupně (jeden dotaz po druhém, podle limitu hry) pošle hledání pro itemy,
-- které jdou koupit teď (nejnižší cena pod limitem) nebo mají jen orientační cenu. Díky tomu má
-- tabulka přesné ceny a množství na KUP bez klikání na každý řádek. Nic nekupuje; během
-- připraveného nákupu se pozastaví, aby ho nepřepsalo.
-- diagnostika (jen čtení, do SavedVariables): jak dlouho trvá načítání cen a dohledávání, ať se na PC
-- dá zjistit, co zdržuje (1.12.). Posledních 30 záznamů.
function AHAdvisor_Timing(kind, n, secs, extra)
  if not DB then return end
  DB.timing = DB.timing or {}
  local e = { t = date("%Y-%m-%d %H:%M:%S"), kind = kind, n = n, s = math.floor((secs or 0) * 10 + 0.5) / 10 }
  for k, v in pairs(extra or {}) do e[k] = v end
  table.insert(DB.timing, e)
  while #DB.timing > 30 do table.remove(DB.timing, 1) end
end

local function scanNext()
  state.scanWait = nil
  local q = state.scanQ
  if not q or #q == 0 or not state.open then
    if state.scanT0 then
      AHAdvisor_Timing("scan", state.scanTotal or 0, GetTime() - state.scanT0,
        { timeouts = state.scanTimeouts or 0, waits = state.scanWaits or 0 })
      state.scanT0 = nil
    end
    state.scanQ = nil
    -- dohledávání skončilo: ukázat i ověřené řádky, které čekaly (itemList, state.verifyN)
    if (state.verifyN or 0) > 0 and AHAdvisor_Refresh then AHAdvisor_Refresh() end
    return
  end
  local ready = not C_AuctionHouse.IsThrottledMessageSystemReady or C_AuctionHouse.IsThrottledMessageSystemReady()
  -- 4.12.: ověřování běží už během načítání cen (scanAdd): mezi dvěma dávkami cen jedno hledání,
  -- pak má přednost další dávka (state.scanGap: v téhle mezeře už se hledalo) – střídají se
  local chunkWaiting = state.pricesRest and #state.pricesRest > 0 and not state.pricesPending and state.scanGap
  if state.armed or not ready or chunkWaiting then
    -- hra ještě nepustí další dotaz: zkusit za 0,25 s (1.12.: po 1 s čekání tvořilo 13 z 19 s dohledávání)
    state.scanWaits = (state.scanWaits or 0) + 1
    if C_Timer and C_Timer.After then C_Timer.After(0.25, function() if not state.scanWait then scanNext() end end) end
    return
  end
  local id = table.remove(q, 1)
  local order = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
  C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(id), { { sortOrder = order, reverseSort = false } }, true)
  state.scanWait = id
  state.scanGap = true
  -- pojistka: když výsledek nepřijde, pokračovat dalším
  if C_Timer and C_Timer.After then
    C_Timer.After(4, function()
      if state.scanWait == id then state.scanTimeouts = (state.scanTimeouts or 0) + 1; scanNext() end
    end)
  end
end

-- výsledek hledání dorazil: když na něj čekalo dohledávání, pokračovat dalším itemem
local function scanGot(id)
  -- k nabídkám si zapamatovat přehled (nejnižší cena + množství) z „Obnovit ceny“ těsně před nimi:
  -- když ho příští Obnovit ceny ukáže stejný, nabídky se nezměnily a znovu se nehledají (readBrowseResults)
  local r, b = state.results[id], state.browse and state.browse[id]
  if r then
    r.scanT = r.t
    r.bsnap = (b and r.t - b.t <= 60) and { min = b.min, qty = b.qty } or nil
  end
  if state.scanWait and state.scanWait == id and C_Timer and C_Timer.After then
    state.scanWait = false
    -- 2.12.: bez pevné pauzy 0,3 s – na další dotaz stejně počká scanNext, až ho hra pustí.
    -- 4.12.: jen když mezitím nezačalo jiné hledání (queueScan na konci načítání cen) – jinak odešly
    -- dva dotazy najednou, výsledek prvního se ztratil a příští Obnovit ceny ho hledalo znovu
    C_Timer.After(0, function() if state.scanWait == false then scanNext() end end)
  end
end

local function queueScan(ids, bagIds, bagMax)
  local q, seen = {}, {}
  -- nejdřív itemy z bagu (záložka Prodej: cena podle fronty bez klikání), když je prodává i někdo jiný
  for _, id in ipairs(bagIds or {}) do
    local m = state.market[id]
    if #q < (bagMax or 5) and not seen[id] and item(id) and m and m.min and not freshResults(id) then
      seen[id] = true
      q[#q + 1] = id
    end
  end
  for _, id in ipairs(ids) do
    local it = item(id)
    local m = state.market[id]
    if not seen[id] and it and m and m.min and (m.approx or m.min <= it.buyLimit) and not freshResults(id)
        and id ~= state.scanWait then   -- právě se hledá (začalo už během načítání cen, scanAdd)
      seen[id] = true
      q[#q + 1] = id
      if #q >= SCAN_MAX + 5 then break end
    end
  end
  -- ověřování už běží (scanAdd během načítání cen): průběh i měření času navázat, nezačínat od nuly
  local running = state.scanT0 and ((state.scanQ and #state.scanQ > 0) or state.scanWait)
  local done = running and math.max(0, (state.scanTotal or 0) - #(state.scanQ or {}) - (state.scanWait and 1 or 0)) or 0
  state.scanQ = q
  state.scanTotal = done + #q + (running and state.scanWait and 1 or 0)   -- pro ukazatel průběhu (AHAdvisor_Progress)
  if #q > 0 and not running then state.scanT0, state.scanTimeouts, state.scanWaits = GetTime(), 0, 0 end
  if #q > 0 and not state.scanWait then scanNext() end
end

-- 4.12.: ověřit nabídky hned, jak přijde dávka cen (nečekat na všechny dávky): přidá do fronty věci,
-- které podle té dávky jdou koupit, a frontu seřadí od nejhlouběji pod limitem. Na konci načítání
-- frontu stejně přestaví AHAdvisor_PricesDone (queueScan) – nic se nehledá dvakrát.
local function scanAdd(ids)
  local running = state.scanT0 and ((state.scanQ and #state.scanQ > 0) or state.scanWait)
  local q = state.scanQ or {}
  local inQ = {}
  for _, id in ipairs(q) do inQ[id] = true end
  local added = 0
  for _, id in ipairs(ids) do
    if not inQ[id] and id ~= state.scanWait and AHAdvisor_CanBuy(id) and not freshResults(id) then
      inQ[id] = true
      q[#q + 1] = id
      added = added + 1
    end
  end
  if added == 0 then return end
  table.sort(q, function(x, y)
    local dx, dy = AHAdvisor_UnderLimit(x), AHAdvisor_UnderLimit(y)
    if dx ~= dy then return dx > dy end
    return x < y
  end)
  state.scanQ = q
  state.scanTotal = (running and state.scanTotal or 0) + added
  if not running then state.scanT0, state.scanTimeouts, state.scanWaits = GetTime(), 0, 0 end
  if not state.scanWait then scanNext() end
end

-- pre = cena se ověřuje dopředu (najetí myší na KUP / výběr řádku), bez hlášek; klik na KUP pak rovnou koupí
local function actionBuy(id, r, pre)
  local it = item(id)
  local a = state.armed

  -- 2. stisk: potvrzení připraveného nákupu
  if a and a.itemID == id and a.kind == "buy-commodity" and a.ready then
    C_AuctionHouse.ConfirmCommoditiesPurchase(id, a.qty)
    -- zapamatovat zvlášť: do deníku se zapíše i když se mezitím „armed“ zruší (jiný klik, hledání)
    state.buying = { itemID = id, qty = a.qty, unit = a.unit, total = a.total }
    state.status = "Kupuji " .. a.qty .. " ks…"
    return
  end
  if a and a.itemID == id and a.kind == "buy-item" then
    C_AuctionHouse.PlaceBid(a.auctionID, a.buyout)
    -- do deníku až když item dorazí do bagu (háček na PlaceBid to už nejspíš založil, podruhé se nezapíše)
    AHAdvisor_TrackItemBuy(a.auctionID, a.buyout, id)
    state.results[id] = nil
    state.armed = nil
    state.status = string.format("Kupuji %d ks za %s/ks…", a.qty, money(a.unit))
    if it.listHour == it.buyHour then
      state.mode = "sell"
      state.status = state.status .. string.format(" Teď vystav: Akce (vyhledá), Akce (připraví), Akce (vystaví na %dh).", it.duration)
    end
    return
  end

  -- 1. stisk: připravit
  local loss, lp, lu = AHAdvisor_RealNet(id)
  if loss and loss < 0 then
    if not pre then
      state.status = string.format("Teď by to bylo se ztrátou: koupíš za %s/ks, prodáš nejvýš za %s/ks – nekupuji.",
        money(lu), money(lp))
    end
    return
  end
  local want = wantUnits(id)
  if want <= 0 then
    state.status = "Nemáš na to peníze, nebo už máš koupeno, kolik trh za kolečko unese."
    return
  end
  if r.kind == "commodity" then
    -- přesně: nejlevnější cizí nabídky do limitu, nejvýš want ks a nejvýš za kolik máš peněz
    local qty = buyEstimate(id, want)
    if qty <= 0 then
      state.status = "Pod limitem " .. money(it.buyLimit) .. " teď nic není."
      return
    end
    local _, est = buyEstimate(id, want)
    local armed = { kind = "buy-commodity", itemID = id, qty = qty, ready = false, pre = pre, est = est }
    state.armed = armed
    local ok, err = pcall(C_AuctionHouse.StartCommoditiesPurchase, id, qty)
    if DB and DB.debug then P(string.format("|cff888888[dbg] StartCommoditiesPurchase(%d, %d) -> %s %s|r", id, qty, tostring(ok), tostring(err))) end
    if not ok then
      state.armed = nil
      if pre then return end
      state.status = "Chyba při zjišťování ceny: " .. tostring(err)
      P(state.status)
      return
    end
    if not pre then state.status = "Ověřuji cenu za " .. qty .. " ks u serveru…" end
    -- když server do 5 s nevrátí cenu, nečekat donekonečna
    if C_Timer and C_Timer.After then
      C_Timer.After(5, function()
        if state.armed == armed and not armed.ready then
          pcall(C_AuctionHouse.CancelCommoditiesPurchase)
          state.armed = nil
          if not armed.pre or armed.clicked then
            state.status = "Server nevrátil cenu (5 s) – nic se nekoupilo. Klikni znovu."
          end
          AHAdvisor_Refresh()
        end
      end)
    end
  else
    local best
    for _, row in ipairs(r.rows) do
      if not row.mine and row.unit <= it.buyLimit and row.qty <= want and (row.buyout or 0) <= AHAdvisor_Spendable()
          and (not best or row.unit < best.unit) then
        best = row
      end
    end
    if not best then
      state.status = "Žádná aukce pod limitem " .. money(it.buyLimit) .. " (ve vhodném množství)."
      return
    end
    state.armed = { kind = "buy-item", itemID = id, auctionID = best.auctionID, buyout = best.buyout, qty = best.qty, unit = best.unit }
    state.status = string.format("Připraveno: %d ks za %s (%s/ks). Stiskni Akce pro koupi.", best.qty, money(best.buyout), money(best.unit))
  end
end

local function actionSell(id, r)
  local it = item(id)
  local count, bag, slot, firstCount = bagScan(id)
  if count <= 0 then
    state.status = "Nemáš v bagu."
    return
  end
  local price, low = sellPrice(id, r.rows)
  -- věc bez cen z PC a nikdo jiný ji neprodává: není podle čeho určit cenu (nikdy nevystavit za 0–1c)
  if price < 1 or (it.bagOnly and not low and (it.sellTarget or 0) <= 0) then
    state.status = "Nevím, za kolik: nikdo jiný to teď neprodává a PC k tomu nemá ceny."
    state.armed = nil
    return
  end
  local a = state.armed
  if a and a.itemID == id and a.kind == "sell" then
    local loc = ItemLocation:CreateFromBagAndSlot(a.bag, a.slot)
    local dur = DURATION_ENUM[a.hours] or 3
    local ok, err
    if r.kind == "commodity" then
      ok, err = pcall(C_AuctionHouse.PostCommodity, loc, dur, a.qty, a.price)
    else
      -- buyout = za jednu aukci (stack kusů); víc stejných nestackovatelných kusů = quantity aukcí po 1 ks
      ok, err = pcall(C_AuctionHouse.PostItem, loc, dur, a.qty, nil, a.price * (a.stack or a.qty))
    end
    state.armed = nil
    if not ok then
      state.status = "Vystavení selhalo: " .. tostring(err)
      P(state.status)
      return
    end
    -- do deníku až po potvrzení: hra může vystavení odmítnout (např. nemáš na zálohu) bez chyby v Lua.
    -- Potvrzení = událost AUCTION_HOUSE_AUCTION_CREATED, nebo kusy zmizely z bagu (kontrola za 3 s).
    state.posting = { itemID = id, qty = a.qty, price = a.price, before = count, hours = a.hours,
                      dep = AHAdvisor_Deposit(id, a.hours, a.qty), money0 = GetMoney() }
    state.results[id] = nil
    state.lastPost = state.lastPost or {}
    state.lastPost[id] = { price = a.price, hours = a.hours, t = GetTime() }
    state.status = string.format("Odesláno: vystavit %d ks za %s/ks na %d h…", a.qty, money(a.price), a.hours)
    if C_Timer and C_Timer.After then
      C_Timer.After(3, function()
        local p = state.posting
        if not p or p.itemID ~= id then return end
        state.posting = nil
        -- vystaveno aspoň něco (víc aukcí naráz může hra udělat jen zčásti) -> zapsat, co opravdu zmizelo
        local gone = p.before - bagScan(id)
        if gone > 0 and gone < p.qty then p.qty = gone end
        if gone >= p.qty then
          AHAdvisor_PostConfirmed(p)
          state.status = string.format("Vystaveno %d ks za %s/ks.", p.qty, money(p.price))
        else
          state.status = "Vystavení se nepovedlo – hra ho odmítla (máš na zálohu?). Do deníku se nezapsalo."
          P(state.status)
        end
        AHAdvisor_Refresh()
      end)
    end
    return
  end

  local qty, stack = AHAdvisor_PostQty(id, bag, slot, count, firstCount, r.kind == "commodity")
  local cut = DATA.cut or 0.05
  local bought = lastBuyPrice(id) or AHAdvisor_MadeCost(id)   -- vyrobené: cena materiálu (3.12.)
  local profit = bought and string.format(", čistě %s/ks", money(price * (1 - cut) - bought)) or ""
  local hours = sellDuration(it)
  -- záloha se platí hned při vystavení: vystavit jen tolik kusů, na kolik máš peníze
  local capNote = ""
  local afford = AHAdvisor_DepositFit(id, hours, qty, GetMoney())
  if afford < 1 then
    state.status = string.format("Na zálohu nemáš: %s na %d h, máš %s. Zkus kratší aukci nebo počkej na peníze z prodeje.",
      money(AHAdvisor_Deposit(id, hours, 1)), hours, money(GetMoney()))
    state.armed = nil
    return
  end
  if afford < qty then qty, capNote = afford, " (na víc kusů nemáš zálohu)" end
  if low and low < price and price == (it.sellFloor or 0) then
    capNote = capNote .. string.format(" – trh %s je pod tvým minimem, vystaví se za minimum a počká, až levnější zmizí", money(low))
  end
  state.armed = { kind = "sell", itemID = id, qty = qty, price = price, bag = bag, slot = slot, hours = hours,
                  stack = (r.kind ~= "commodity") and math.min(stack, qty) or nil }
  state.status = string.format("Připraveno: vystavit %d ks za %s/ks na %d h%s%s. Stiskni Akce.", qty, money(price), hours,
    profit, capNote)
end

-- ===== veřejné funkce (tlačítka + klávesy) =====

function AHAdvisor_Search()
  doSearch(state.selected)
  AHAdvisor_Refresh()
end

-- délka aukce pro vybraný item: 2 -> 8 -> 24 -> 2 h (cena se upraví podle délky)
function AHAdvisor_CycleDuration(id)
  id = id or state.selected
  if not id then return end
  local it = item(id)
  local nextDur = { [2] = 8, [8] = 24, [24] = 2 }
  local d = nextDur[sellDuration(it)] or 24
  state.sellDurs[it] = d
  state.selected = id   -- graf v detailu ukáže tenhle item s novou délkou aukce
  if state.armed and state.armed.kind == "sell" and state.armed.itemID == id then state.armed = nil end
  state.status = string.format("%s: délka aukce %d h, cílová cena %s.", it.name, d, money(targetFor(it, d)))
  AHAdvisor_Refresh()
end

-- tlačítko VYSTAVIT v tabulce prodeje: 1. klik = vyhledat + připravit cenu, 2. klik (POTVRDIT) = vystavit
function AHAdvisor_RowSell(id)
  if not id then return end
  local a = state.armed
  if a and a.kind == "sell" and a.itemID == id then
    local r = freshResults(id) or state.results[id]
    if r then actionSell(id, r) else state.armed = nil; doSearch(id) end
    AHAdvisor_Refresh()
    return
  end
  if a and a.kind == "buy-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
  state.selected, state.armed, state.status = id, nil, ""
  state.mode = "sell"
  local r = freshResults(id)
  if r then
    actionSell(id, r)
  else
    state.pendingSell = id           -- po příchodu výsledků se vystavení jen připraví (nic neodešle)
    doSearch(id)
  end
  AHAdvisor_Refresh()
end

-- tlačítko KUP v řádku. Hromadné zboží: ověření ceny i potvrzení nákupu hra dovolí jen z kliknutí
-- (1 klik = 1 akce), takže 1. klik ověří cenu (nebo už ji ověřil klik na řádek, AHAdvisor_PreQuote)
-- a 2. klik koupí za ověřenou cenu. Jedna aukce (kus) se koupí hned prvním klikem z čerstvých výsledků.
function AHAdvisor_RowBuy(id)
  if not id then return end
  local a = state.armed
  state.mode = "buy"
  if a and a.itemID == id and (a.kind == "buy-item" or (a.kind == "buy-commodity" and a.ready)) then
    local r = freshResults(id)
    if r then actionBuy(id, r) else state.armed = nil; doSearch(id) end
    AHAdvisor_Refresh()
    return
  end
  if a and a.itemID == id and a.kind == "buy-commodity" then   -- cena se právě ověřuje
    a.clicked, a.pre = true, nil
    state.status = "Ověřuji cenu u serveru – hned potom klikni KUP ještě jednou."
    AHAdvisor_Refresh()
    return
  end
  if state.selected ~= id or a then
    if a and a.kind == "buy-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
    state.selected, state.armed, state.status = id, nil, ""
  end
  local r = freshResults(id)
  if r then
    actionBuy(id, r)
    -- kusová aukce: je známá z výsledků -> koupit hned tímto klikem
    local b = state.armed
    if r.kind == "item" and b and b.kind == "buy-item" and b.itemID == id then actionBuy(id, r) end
  else
    state.pendingBuy = id            -- po příchodu výsledků se nákup jen připraví (nic nekoupí)
    doSearch(id)
  end
  AHAdvisor_Refresh()
end

-- ověřit cenu dopředu (StartCommoditiesPurchase jen zjistí cenu, nic nekoupí). Volat JEN z kliknutí
-- (klik na řádek) – z najetí myší / časovače / události ji hra zablokuje (30.11. „UNKNOWN()“).
-- Jen když jsou čerstvé výsledky, neběží dohledávání cen ani nákup.
local QUOTE_MAX_AGE = 20   -- s; starší ověřená cena se při najetí myší ověří znovu
function AHAdvisor_PreQuote(id)
  if not id or not state.open or state.tab ~= "buy" or state.buying or state.pendingBuy then return end
  if state.scanQ and #state.scanQ > 0 then return end
  local a = state.armed
  if a and a.itemID == id and (a.kind ~= "buy-commodity" or not a.ready or GetTime() - (a.t or 0) < QUOTE_MAX_AGE) then
    return
  end
  local r = freshResults(id)
  if not r or r.kind ~= "commodity" or wantUnits(id) <= 0 or buyEstimate(id, wantUnits(id)) <= 0 then return end
  if not AHAdvisor_CanBuy(id) then return end   -- pod Min. zisk / ztráta: cenu neověřovat (nekupuje se)
  if a then
    if not a.pre then return end   -- rozdělaný nákup / vystavení, které spustil klik, nepřepisovat
    if a.kind == "buy-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
    state.armed = nil
  end
  actionBuy(id, r, true)
  AHAdvisor_Refresh()
end

-- další dávka cen (max PRICE_CHUNK itemů v jednom dotazu); další pošle readBrowseResults po odpovědi.
-- Nic se nevynechá: dávka bez odpovědi do PRICE_TIMEOUT s se pošle hned znovu, podruhé se odloží
-- na konec (state.pricesLater) a zkusí ještě jednou; co nevyjde ani potřetí, je state.pricesMissing.
-- Zaneprázdněná aukce = počkat (každou 1 s, nejvýš PRICE_BUSY_MAX s), ne přestat.
local PRICE_TIMEOUT, PRICE_BUSY_MAX = 6, 60
function AHAdvisor_PriceChunk(retry)
  if not state.open then state.pricesRest, state.pricesLater = nil, nil return end
  local rest = state.pricesRest
  if (not rest or #rest == 0) and state.pricesLater and #state.pricesLater > 0 then
    rest, state.pricesLater = state.pricesLater, nil   -- poslední pokus o odložené dávky
    state.pricesRest = rest
  end
  if not rest or #rest == 0 then
    state.pricesRest = nil
    AHAdvisor_PricesDone()
    return
  end
  if not canQuery() then
    -- 4.12.: zkoušet po 0,25 s (retry = vteřiny čekání): mezi dávkami teď běží i ověřování nabídek
    -- (readBrowseResults), hra pustí další dotaz za chvilku – nečekat zbytečně celou vteřinu
    retry = (type(retry) == "number" and retry or 0) + 0.25
    if retry <= PRICE_BUSY_MAX and C_Timer and C_Timer.After then
      state.status = retry > 3 and "Aukce je zaneprázdněná – ceny načtu, až se uvolní…" or "Zjišťuji aktuální ceny…"
      C_Timer.After(0.25, function() if state.open and not state.pricesPending then AHAdvisor_PriceChunk(retry) end end)
    else
      -- ani po minutě se neuvolnila: zbytek bez aktuální ceny, ale tabulku dokončit
      state.pricesMissing = state.pricesMissing or {}
      for _, id in ipairs(rest) do state.pricesMissing[id] = true end
      for _, id in ipairs(state.pricesLater or {}) do state.pricesMissing[id] = true end
      state.pricesRest, state.pricesLater = nil, nil
      AHAdvisor_PricesDone()
    end
    AHAdvisor_Refresh() return
  end
  local keys = {}
  state.pricesPending = {}
  -- 4.12.: první dávka Nákupu malá (věci nejblíž limitu, viz AHAdvisor_Prices) -> odpověď přijde dřív
  local size = state.priceSmall and PRICE_FIRST or PRICE_CHUNK
  state.priceSmall = nil
  while #keys < size and #rest > 0 do
    local id = table.remove(rest, 1)
    state.pricesPending[id] = true
    keys[#keys + 1] = C_AuctionHouse.MakeItemKey(id)
  end
  if #rest == 0 then state.pricesRest = nil end
  local order = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
  C_AuctionHouse.SearchForItemKeys(keys, { { sortOrder = order, reverseSort = false } })
  state.scanGap = nil   -- po téhle dávce smí jedno ověření nabídek (scanNext)
  local sent = GetTime()
  state.pricesSent = sent
  if C_Timer and C_Timer.After then
    C_Timer.After(PRICE_TIMEOUT, function()
      if state.open and state.pricesPending and state.pricesSent == sent then AHAdvisor_PriceTimeout() end
    end)
  end
  state.status = "Zjišťuji aktuální ceny… (zbývá " .. (state.pricesRest and #state.pricesRest or 0) .. ")"
  AHAdvisor_Refresh()
end

-- hra na dávku neodpověděla: 1. -> hned znovu, 2. -> na konec, 3. -> bez aktuální ceny
function AHAdvisor_PriceTimeout()
  local pend = state.pricesPending or {}
  state.pricesPending = nil
  state.priceTries = state.priceTries or {}
  local again = {}
  for id in pairs(pend) do
    local t = (state.priceTries[id] or 0) + 1
    state.priceTries[id] = t
    if t == 1 then
      again[#again + 1] = id
    elseif t == 2 then
      state.pricesLater = state.pricesLater or {}
      table.insert(state.pricesLater, id)
    else
      state.pricesMissing = state.pricesMissing or {}
      state.pricesMissing[id] = true
    end
  end
  table.sort(again)
  state.pricesRest = state.pricesRest or {}
  for i = #again, 1, -1 do table.insert(state.pricesRest, 1, again[i]) end
  if C_Timer and C_Timer.After then
    C_Timer.After(1, function() if state.open and not state.pricesPending then AHAdvisor_PriceChunk() end end)
  end
end

-- co addon právě načítá (pro ukazatel průběhu v titulku): popisek, hotovo, celkem; nil = nic
function AHAdvisor_Progress()
  if not state.open then return nil end
  if state.pricesRest or state.pricesPending or state.pricesLater then
    local pend = 0
    for _ in pairs(state.pricesPending or {}) do pend = pend + 1 end
    local total = math.max(1, state.priceTotal or 1)
    local left = (state.pricesRest and #state.pricesRest or 0) + pend + (state.pricesLater and #state.pricesLater or 0)
    return "Načítám ceny", math.max(0, total - left), total
  end
  if (state.scanQ and #state.scanQ > 0) or state.scanWait then
    local total = math.max(1, state.scanTotal or 1)
    local left = (state.scanQ and #state.scanQ or 0) + (state.scanWait and 1 or 0)
    return "Zjišťuji nabídky", math.max(0, total - left), total
  end
  if state.owned == nil and state.tab == "own" then return "Načítám tvoje aukce", 0, 1 end
  return nil
end

-- itemy, jejichž ceny potřebuje záložka (2.12.: dřív se při každém Obnovit ceny načítalo všechno,
-- ~230 itemů / 6–8 s, i v Prodeji s pár věcmi v bagu)
--   Nákup = plán + všechny řádky tabulky (i skryté – podle ceny se pozná, že item jde koupit)
--   Prodej = věci v bagu, Moje aukce = tvoje aukce, Profese = materiály a výrobky receptů
function AHAdvisor_TabIDs(tab)
  local ids, seen = {}, {}
  local function add(id)
    if id and not seen[id] then seen[id] = true ids[#ids + 1] = id end
  end
  if tab == "buy" then
    if AHAdvisor_PlanList then for _, id in ipairs((AHAdvisor_PlanList())) do add(id) end end
    for _, id in ipairs(fullList()) do add(id) end
  elseif tab == "sell" then
    if AHAdvisor_SellList then for _, id in ipairs((AHAdvisor_SellList())) do add(id) end end
  elseif tab == "own" then
    for _, info in ipairs(state.owned or {}) do add(info.itemKey and info.itemKey.itemID) end
  elseif tab == "prof" then
    for _, id in ipairs(state.liveIDs or {}) do add(id) end   -- Favor / můj boost: bedýnky a náplně první
    if AHAdvisor_ProfIDs and DB and DB.prof then for _, id in ipairs(AHAdvisor_ProfIDs()) do add(id) end end
  end
  return ids
end

-- aktuální ceny (nejnižší cena + množství) pro aktuální záložku, po dávkách.
-- onlyStale = jen itemy bez ceny nebo s cenou starší než 5 min (přepnutí záložky): připojí se
-- k probíhajícímu načítání; jinak (tlačítko Obnovit ceny, otevření aukce) nové kolo pro celou záložku
local PRICE_STALE = 300
function AHAdvisor_Prices(onlyStale)
  local ids = AHAdvisor_TabIDs(state.tab or "buy")
  if onlyStale then
    local now, keep = GetTime(), {}
    for _, id in ipairs(ids) do
      local m = state.market[id]
      if not m or now - (m.t or 0) > PRICE_STALE then keep[#keep + 1] = id end
    end
    ids = keep
    if #ids == 0 then return end
    if state.pricesRest or state.pricesPending then
      state.pricesRest = state.pricesRest or {}
      for _, id in ipairs(ids) do table.insert(state.pricesRest, id) end
      state.priceTotal = (state.priceTotal or 0) + #ids
      return
    end
  end
  if #ids == 0 then return end
  if (state.tab or "buy") == "buy" then
    -- 4.12.: nejdřív itemy, které posledně byly (nebo bývají) nejlevněji vůči limitu – jejich cena přijde
    -- v první dávce. Řádky vidět před načítáním zůstanou, nové počkají na ověření (itemList).
    local rank = {}
    for i, id in ipairs(ids) do
      local it, m = DATA.items[id], state.market[id]
      local p = (m and m.min) or (it and it.snapP10)
      local lim = it and it.buyLimit or 0
      rank[id] = (p and lim > 0) and (p / lim) or (2 + i / 1e6)
    end
    table.sort(ids, function(x, y)
      if rank[x] ~= rank[y] then return rank[x] < rank[y] end
      return x < y
    end)
    local shown = {}
    for _, id in ipairs(state.buyAll or {}) do shown[id] = true end
    state.prevShown = shown
    state.priceSmall = #ids > PRICE_CHUNK   -- má smysl jen u víc dávek
  end
  state.pricesTab = state.tab or "buy"   -- pro koho se načítá (dohledávání nabídek po načtení cen)
  -- probíhající dávka doběhne; její odpověď už se započítá k novému seznamu
  state.pricesRest = ids
  state.pricesLater, state.priceTries, state.pricesMissing = nil, nil, nil   -- nové kolo od začátku
  state.priceTotal = #ids   -- pro ukazatel průběhu (AHAdvisor_Progress)
  state.priceT0 = GetTime()
  if not state.pricesPending or GetTime() - (state.pricesSent or 0) > PRICE_TIMEOUT then   -- odpověď nepřišla
    state.pricesPending = nil
    AHAdvisor_PriceChunk()
  end
end

function AHAdvisor_Action()
  local id = state.selected
  if not id then return end
  local r = freshResults(id)
  if not r then
    doSearch(id)
  elseif state.mode == "buy" then
    actionBuy(id, r)
  else
    actionSell(id, r)
  end
  AHAdvisor_Refresh()
end

-- tlačítko „Další item“: další řádek tabulky (jen to, co je vidět – „Jen koupitelné“), za posledním první
function AHAdvisor_Next()
  AHAdvisor_Move(1, true)
end

-- klávesa „režim“: přepíná záložky Nákup / Prodej
function AHAdvisor_ToggleMode()
  AHAdvisor_SetTab(state.tab == "sell" and "buy" or "sell")
end

-- ===== UI =====

local frame, title, detail, detailIcon, rowButtons = nil, nil, nil, nil, {}
local bAction, bNext
local scrollUp, scrollDown, pageText
local headerButtons = {}

-- sloupce tabulky: x = odsazení od levého okraje řádku, w = šířka
local ROW_H = 40   -- 1.12.: z 32 (větší cíle pro kurzor na Decku); 8 × 40 = stejná výška jako 10 × 32
local HEAD_H = 30   -- výška hlavičky tabulek (velká, ať se na Steam Decku dobře trefuje)
local COLS = {
  -- 1.12.: okno o 100 širší (na Decku bylo místo) -> delší názvy itemů, ostatní sloupce o 100 vpravo
  -- 4.12.: název od x 42 (ikonka v řádku má 36 bodů od x 2 – při 30 text zasahoval do ikonky)
  { key = "name",   label = "Item",         x = 42,  w = 268, justify = "LEFT",   sort = "name" },
  { key = "buy",    label = "Koupit?",      x = 314, w = 80,  justify = "CENTER", sort = "time" },
  { key = "market", label = "Cena teď",     x = 398, w = 84,  justify = "RIGHT",  sort = "market" },
  { key = "limit",  label = "Max",          x = 486, w = 84,  justify = "RIGHT",  sort = "limit" },
  { key = "net",    label = "Zisk/ks",      x = 574, w = 84,  justify = "RIGHT",  sort = "net" },
  { key = "roi",    label = "Výnos",        x = 662, w = 56,  justify = "RIGHT",  sort = "score" },
  { key = "total",  label = "Zisk celkem",  x = 722, w = 90,  justify = "RIGHT",  sort = "total" },
  { key = "hit",    label = "Vyšlo",        x = 816, w = 50,  justify = "RIGHT",  sort = "hit" },
  -- kolik cizích kusů bude levněji / za stejnou cenu, až to vystavíš za cílovou cenu
  { key = "ahead",  label = "Před tebou",   x = 870, w = 66,  justify = "RIGHT",  sort = "ahead" },
  { key = "now",    label = "",             x = 940, w = 130, justify = "CENTER", sort = "now" },
}
local FRAME_W = 1100

local coins = FH.money   -- (starší jméno, stejné jako money)

local function itemIcon(id)
  local icon
  if C_Item and C_Item.GetItemIconByID then icon = C_Item.GetItemIconByID(id) end
  if not icon and GetItemIcon then icon = GetItemIcon(id) end
  return icon or 134400   -- otazník
end

local function qualityColor(id)
  local q
  if C_Item and C_Item.GetItemQualityByID then q = C_Item.GetItemQualityByID(id) end
  local c = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
  return c and c.hex or "|cffffffff"
end

local function selectItem(id)
  if state.armed and state.armed.kind == "buy-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
  state.selected = id
  state.clicked = id   -- vybráno kliknutím: v Nákupu zůstane vidět, i když teď nejde koupit (itemList)
  state.armed = nil
  state.status = ""
  local count = bagScan(id)
  state.mode = autoMode(id)
end

-- odpočet do nákupní hodiny: "TEĎ" (v té hodině), jinak "za 36m" / "za 1h 47m"
-- cheap: true = živá cena je pod limitem, false = je nad limitem, nil = živou cenu neznáme
-- odhad, kdy se to vyplatí koupit: nejbližší další hodina, kdy byla v posledních dnech nejnižší
-- cena pod limitem aspoň v polovině dnů (it.cheapAt z advise.py, % dnů po hodinách místního času).
-- Vrací hodina, % dnů – nebo nil (v historii skoro nikdy).
function AHAdvisor_NextCheap(it)
  local ca = it and it.cheapAt
  if not ca then return nil end
  local h = tonumber(date("%H"))
  for k = 1, 23 do
    local hh = (h + k) % 24
    if (ca[hh + 1] or 0) >= 50 then return hh, ca[hh + 1] end
  end
  return nil
end

-- kupuje se kdykoli, když je cena pod limitem (hodina nákupu už nerozhoduje);
-- u „drahé“ hour = odhad, kdy bývá levně (AHAdvisor_NextCheap)
local function countdown(hour, cheap)
  if cheap == true then return "|cff00ff00TEĎ|r" end
  if cheap == false then
    return "|cffff6060drahé|r" .. (hour and string.format(" |cff888888~%dh|r", hour) or "")
  end
  return "|cff888888?|r"
end

local bestOption = planOption

local function hitColor(hit)
  if hit >= 0.8 then return "|cff00ff00" end
  if hit >= 0.6 then return "|cffffd200" end
  return "|cffff8040"
end

-- kolik cizích kusů bude před tebou, až koupené vystavíš za cílovou cenu: kusy za cenu <= cíl,
-- bez těch, které sám koupíš (nejlevnější pod limitem). nil = item ještě nebyl hledán.
local function aheadAfterBuy(id)
  local it = item(id)
  local n = it and unitsAhead(id, it.sellTarget)
  if not n then return nil end
  local q = buyEstimate(id, math.max(1, wantUnits(id)))
  return math.max(0, n - (q or 0))
end
SORTS.ahead = { function(id) return aheadAfterBuy(id) or math.huge end, true }

-- jde teď něco koupit = řádek má tlačítko KUP: živá cena pod limitem, chceš aspoň 1 ks, z čerstvých
-- výsledků přesně (jinak podle nejnižší ceny) něco vyjde a nákup není ztrátový. Podle toho se v Nákupu
-- i filtrují řádky (itemList).
function AHAdvisor_CanBuy(id)
  local it, live = DATA.items[id], state.market[id]
  if not (it and live and live.min and not live.approx and live.min <= (it.buyLimit or 0)) then return false end
  local want = wantUnits(id)
  if not (want > 0 and (buyEstimate(id, want)) > 0 and not AHAdvisor_Loss(id)) then return false end
  -- malý zisk se za riziko nevyplatí: „Zisk celkem“ (sloupec) aspoň DB.minProfit (Nastavení: Min. zisk)
  -- a „Výnos“ (sloupec) aspoň DB.minRoi (Nastavení: Min. výnos)
  return expectedTotal(it, id) >= AHAdvisor_MinProfit() and AHAdvisor_RoiOk(id)
end

-- výnos = marže × úspěšnost (sloupec „Výnos“, SORTS.score); hranice DB.minRoi, výchozí 30 % (1.12.:
-- itemy pod 30 % se nekupují – Potion of Beast Slaying +9 %, Black Dragonscale +20 %)
local MIN_ROIS = { 0, 0.15, 0.30, 0.50 }
function AHAdvisor_MinRoi() return (DB and DB.minRoi) or 0.30 end
function AHAdvisor_Roi(id)
  local it = DATA.items[id]
  return it and SORTS.score[1](id, it) or 0
end
-- porovnání v celých procentech, jak je vidět ve sloupci (29,6 % = „+30%“ projde)
function AHAdvisor_RoiOk(id)
  return math.floor(AHAdvisor_Roi(id) * 100 + 0.5) >= math.floor(AHAdvisor_MinRoi() * 100 + 0.5)
end
function AHAdvisor_CycleMinRoi()
  local cur, nxt = AHAdvisor_MinRoi(), MIN_ROIS[1]
  for i, v in ipairs(MIN_ROIS) do if math.abs(v - cur) < 1e-9 then nxt = MIN_ROIS[i % #MIN_ROIS + 1] end end
  DB.minRoi = nxt
  state.scroll = 0
  AHAdvisor_FreezeBuyable()
  AHAdvisor_Refresh()
end

-- hranice zisku pro KUP: DB.minProfit (v měďácích), výchozí 10s; tlačítko přepíná MIN_PROFITS
local MIN_PROFITS = { 0, 1000, 2500, 5000, 10000 }
function AHAdvisor_MinProfit() return (DB and DB.minProfit) or 1000 end
function AHAdvisor_CycleMinProfit()
  local cur, nxt = AHAdvisor_MinProfit(), MIN_PROFITS[1]
  for i, v in ipairs(MIN_PROFITS) do if v == cur then nxt = MIN_PROFITS[i % #MIN_PROFITS + 1] end end
  DB.minProfit = nxt
  state.scroll = 0
  AHAdvisor_FreezeBuyable()
  AHAdvisor_Refresh()
end

local function fillRow(b, id, h)
  local it = item(id)
  local count = bagScan(id)
  local dim = not inPlan(id)
  local function c(s) return dim and ("|cff9d9d9d" .. s .. "|r") or s end
  b.icon:SetTexture(itemIcon(id))
  b.icon:SetDesaturated(dim)
  local have = {}
  local onAH = onAuction(id)
  if onAH > 0 then have[#have + 1] = onAH .. " na AH" end
  if count > 0 then have[#have + 1] = count .. " v bagu" end
  local haveTxt = (#have > 0) and (" |cff66ccff(" .. table.concat(have, ", ") .. ")|r") or ""
  -- 4.12.: it.slow = povolená delší fronta kvůli levné záloze -> fialově „pomalé“ (může se prodávat hůř)
  b.cells.name:SetText(tx((dim and "|cff9d9d9d" or qualityColor(id)) .. it.name .. "|r"
    .. (it.slow and " |cffd080ff[pomalé]|r" or "") .. AHAdvisor_HistIcon(id) .. haveTxt))
  local lm = state.market[id]
  local cheap = nil
  if lm and not lm.approx then cheap = (lm.min ~= nil and lm.min <= it.buyLimit) end
  local loss = AHAdvisor_Loss(id)
  b.cells.buy:SetText(tx(loss and "|cffff6060ztráta|r" or countdown(cheap == false and AHAdvisor_NextCheap(it) or nil, cheap)))
  b.cells.limit:SetText(c(coins(it.buyLimit)))
  -- aktuální cena: živá z aukce (tlačítko Ceny / hledání), jinak šedě ze staženého snímku
  local m = state.market[id]
  if m and m.min and m.approx then
    -- u jednotlivých kusů (ne hromadné zboží) hra v přehledu ukazuje i aukce jen na přihoz – neověřené
    b.cells.market:SetText("|cffaaaaaa~" .. coins(m.min) .. "?|r")
  elseif m and m.min then
    local col = (m.min <= it.buyLimit) and "|cff00ff00" or "|cffff6060"
    b.cells.market:SetText(col .. coins(m.min) .. "|r")
  elseif m then
    b.cells.market:SetText("|cff666666nic|r")
  elseif (it.snapP10 or 0) > 0 then
    b.cells.market:SetText("|cff808080~" .. money(it.snapP10) .. "|r")
  else
    b.cells.market:SetText("|cff666666?|r")
  end
  -- Zisk/ks: po načtení nabídek (klik na řádek) skutečný = koupíš teď a hned vystavíš za cenu, kterou
  -- addon nabídne (červeně ztráta); bez nabídek „~“ = odhad z historie (prodej za cíl)
  local real = AHAdvisor_RealNet(id)
  local o = bestOption(it)
  if real then
    b.cells.net:SetText(real < 0 and ("|cffff6060" .. coins(real) .. "|r") or c(coins(real)))
  else
    b.cells.net:SetText(o and c("|cff9d9d9d~|r" .. coins(o.net)) or "|cff666666-|r")
  end
  -- výnos = marže × úspěšnost: kolik % na vložených penězích vyděláš v průměru za kolečko
  -- (spojuje „kolik vydělám, když se to prodá“ a „jak často se to prodá“)
  local roi = SORTS.score[1](id, it)
  b.cells.roi:SetText((dim and "|cff9d9d9d" or (roi >= 0.3 and "|cff00ff00" or (roi >= 0.15 and "|cffffd200" or "|cffcccccc")))
    .. "+" .. math.floor(roi * 100 + 0.5) .. "%|r")
  -- marže bez ohledu na úspěšnost je vidět v popisu dole
  local n, total = plannedUnits(id), expectedTotal(it, id)
  b.cells.total:SetText(n > 0 and (inPlan(id) and "|cffffffff" or "|cffcccccc") .. coins(total) .. "|r" or "|cff666666nemáš|r")
  local hit = it.hit or 0
  b.cells.hit:SetText((dim and "|cff9d9d9d" or hitColor(hit)) .. math.floor(hit * 100 + 0.5) .. "%|r")
  -- „Před tebou“: kolik cizích kusů se prodá dřív než tvoje (zelená „nikdo“ = budeš nejlevnější)
  local ahead = aheadAfterBuy(id)
  b.cells.ahead:SetText(ahead == nil and "|cff666666?|r"
    or (ahead == 0 and "|cff00ff00nikdo|r") or (ahead .. " ks"))
  local now = ""
  -- tlačítko KUP v řádku: živá cena je pod limitem a máš peníze aspoň na 1 ks
  local live = state.market[id]
  local a = state.armed
  local armedHere = a and a.itemID == id and (a.kind == "buy-item" or (a.kind == "buy-commodity" and a.ready))
  local want = wantUnits(id)
  local canBuy = AHAdvisor_CanBuy(id)
  if armedHere then
    -- cena ověřená u serveru: klik koupí hned za tuhle částku
    b.buyBtn:SetText(tx("|cff40ff40KUP " .. (a.qty or 1) .. " ks|r\n|cffffffff" .. coins(a.total or a.buyout or 0) .. "|r"))
    b.buyBtn:Show()
    now = ""
  elseif canBuy or (state.pendingBuy == id) or (a and a.itemID == id and a.kind == "buy-commodity") then
    -- na tlačítku rovnou kolik kusů nejvýš koupí
    b.buyBtn:SetText(tx((state.pendingBuy == id or (a and a.itemID == id)) and "..." or (function()
      local q, t, exact = buyEstimate(id, want)
      if q <= 0 then return "..." end
      return "KUP " .. q .. " ks\n|cffffffff" .. (exact and "" or "~") .. coins(t) .. "|r"
    end)()))
    b.buyBtn:Show()
    now = ""
  else
    b.buyBtn:Hide()
  end
  b.cells.now:SetText(tx(now))
  b.sel:SetShown(id == state.selected)
  b.itemID = id
end

-- ===== plán na tvoje peníze (pořadí pro načítání cen) =====
-- co jde koupit hned nahoru, zbytek podle hodiny nákupu
local function planList()
  local plan = currentPlan()
  local ids = {}
  for id in pairs(plan) do ids[#ids + 1] = id end
  -- co jde koupit hned (živá cena pod limitem) nahoru, zbytek podle hodiny nákupu
  local function nowOk(id)
    local m = state.market[id]
    return m and not m.approx and m.min and m.min <= DATA.items[id].buyLimit and true or false
  end
  table.sort(ids, function(a, b)
    local na, nb = nowOk(a), nowOk(b)
    if na ~= nb then return na end
    local pa, pb = plan[a] * netPerUnit(DATA.items[a]), plan[b] * netPerUnit(DATA.items[b])
    if pa ~= pb then return pa > pb end
    return a < b
  end)
  return ids, plan
end

AHAdvisor_PlanList = planList   -- pro AHAdvisor_Prices (definovaný výš)


-- ===== tabulka prodeje =====
-- 4.12.: při písmu 17 se nevešla cena (tlačítko), délka „8h / 0/3 dní“ a „vyrob. 22s 60c“ -> Item užší
local SELL_COLS = {
  { key = "name",   label = "Item",        x = 42,  w = 210, justify = "LEFT" },
  { key = "bag",    label = "V bagu",      x = 254, w = 60,  justify = "RIGHT" },
  { key = "bought", label = "Koupeno za",  x = 318, w = 112, justify = "RIGHT" },
  { key = "market", label = "Trh teď",     x = 434, w = 84,  justify = "RIGHT" },
  { key = "price",  label = "Vystavit za", x = 524, w = 118, justify = "RIGHT" },
  { key = "dur",    label = "Délka",       x = 646, w = 80,  justify = "CENTER" },
  { key = "net",    label = "Čistě/ks",    x = 730, w = 90,  justify = "RIGHT" },
  { key = "total",  label = "Celkem",      x = 824, w = 90,  justify = "RIGHT" },
  { key = "act",    label = "",            x = 922, w = 148, justify = "CENTER" },
}
local sellRows, sellHeader, tabBuy, tabSell = {}, {}, nil, nil

-- ===== moje aukce =====
local OWN_COLS = {
  { key = "name",   label = "Item",       x = 42,  w = 208, justify = "LEFT" },
  -- pořadí (1.12.): za kolik koupeno -> za kolik visí -> trh teď (porovnání vedle sebe) -> součty
  { key = "qty",    label = "Ks",         x = 254, w = 36,  justify = "RIGHT" },
  { key = "bought", label = "Koupeno/ks", x = 294, w = 84,  justify = "RIGHT" },
  { key = "unit",   label = "Za/ks",      x = 382, w = 84,  justify = "RIGHT" },
  { key = "market", label = "Na AH teď",  x = 470, w = 90,  justify = "RIGHT" },
  -- o kolik je nejlevnější nabídka pod tvou cenou (−) / nad ní (+), barvou jako „Na AH teď“ (1.12.)
  { key = "diff",   label = "O kolik",    x = 564, w = 90,  justify = "RIGHT" },
  { key = "total",  label = "Celkem",     x = 658, w = 84,  justify = "RIGHT" },
  { key = "net",    label = "Čistě",      x = 746, w = 84,  justify = "RIGHT" },
  { key = "status", label = "Stav",       x = 834, w = 160, justify = "LEFT" },
}   -- vpravo od „Stav“ tlačítko Zrušit (x 1000, viz tabulka mých aukcí)
local ownRows, ownHeader, tabOwn = {}, {}, nil
state.owned = nil   -- seznam vlastních aukcí z OWNED_AUCTIONS_UPDATED

local function queryOwned()
  if not state.open or not C_AuctionHouse.QueryOwnedAuctions then return end
  local order = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Name) or 2
  pcall(C_AuctionHouse.QueryOwnedAuctions, { { sortOrder = order, reverseSort = false } })
end

local function readOwned()
  local list = {}
  local n = (C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions()) or 0
  for i = 1, n do
    local ok, info = pcall(C_AuctionHouse.GetOwnedAuctionInfo, i)
    if ok and info then list[#list + 1] = info end
  end
  state.owned = list
  state.ownedAt = GetTime()   -- odpočty (zbývá / peníze za) se od téhle chvíle dopočítávají
  -- zrušená aukce zmizela ze seznamu -> zrušení proběhlo (když server nepošle AUCTION_CANCELED)
  if state.cancels and state.cancels[1] then
    local have = {}
    for _, info in ipairs(list) do if info.auctionID then have[info.auctionID] = true end end
    for i = #state.cancels, 1, -1 do
      local c = state.cancels[i]
      if not have[c.auctionID] then AHAdvisor_ConfirmCancel(c.auctionID)
      elseif GetTime() - c.t > 60 then table.remove(state.cancels, i) end
    end
  end
  if AHAdvisor_SaveWallet then AHAdvisor_SaveWallet() end
  -- tvoje aukce dorazily až po načtení cen -> jejich ceny („Na AH teď“) doplnit jedním dotazem
  local missing = false
  for _, info in ipairs(list) do
    local id = info.itemKey and info.itemKey.itemID
    if id and not state.market[id] then missing = true break end
  end
  if missing and not state.pricesPending and not state.pricesRest and not state.ownPricesAsked
     and C_Timer and C_Timer.After then
    state.ownPricesAsked = true
    C_Timer.After(0.5, function()
      state.ownPricesAsked = nil
      if state.open and AHAdvisor_Prices then AHAdvisor_Prices() end
    end)
  end
end

-- peněženka pro rozpočet na PC (advise.py si ji jen přečte ze SavedVariables): zlato + kolik peněz
-- je v nakoupeném zboží (bagy + tvoje aukce, za nákupní cenu z deníku). Po vykoupení aukce zlato
-- klesne, ale zboží se prodá a peníze se vrátí – plán proto počítá s celým kapitálem, kolik kusů
-- koupit teď hlídá addon podle zlata v kapse. Ukládá se při otevření AH, načtení tvých aukcí a
-- při /reload / odhlášení. Neukládají se žádná jména. Každá postava účtu má svou peněženku
-- (DB.wallets[GUID postavy]) – SavedVariables jsou společné pro celý účet a postavy by se přepisovaly.
function AHAdvisor_SaveWallet()
  if not DB then return end
  local key = (UnitGUID and UnitGUID("player")) or "?"
  DB.wallets = DB.wallets or {}
  DB.wallet = nil   -- stará společná peněženka (před 28.11.) – nevěděla, čí je
  local w = DB.wallets[key] or {}
  local bags, counts = 0, {}
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      local id = slotItemID(bag, slot)
      if id then counts[id] = (counts[id] or 0) + slotCount(bag, slot) end
    end
  end
  for id, n in pairs(counts) do
    local a = avgBuy(id)
    if a then bags = bags + n * a end
  end
  w.ts, w.t, w.gold, w.bags = time(), date("%Y-%m-%d %H:%M"), GetMoney(), math.floor(bags)
  if state.owned then   -- tvoje aukce jsou známé jen po otevření AH; jinak zůstane poslední hodnota
    local auc = 0
    for _, info in ipairs(state.owned) do
      local id = info.itemKey and info.itemKey.itemID
      local a = id and avgBuy(id)
      if a then auc = auc + (info.quantity or 1) * a end
    end
    w.auctions, w.auctionsTs = math.floor(auc), time()
  end
  DB.wallets[key] = w
end

local function fmtLeft(sec)
  if not sec then return "?" end
  local h = math.floor(sec / 3600)
  if h >= 1 then return string.format("zbývá %dh%02dm", h, math.floor((sec % 3600) / 60)) end
  return string.format("zbývá %dm", math.max(1, math.floor(sec / 60)))
end

local function fillOwnRow(b, info)
  local id = info.itemKey and info.itemKey.itemID
  local it = id and item(id)
  local name = (it and it.name) or (C_Item and C_Item.GetItemNameByID and id and C_Item.GetItemNameByID(id)) or tostring(id)
  local qty = info._qty or info.quantity or 1     -- _qty/_unit: sloučené stejné aukce (groupOwned)
  local amount = info.buyoutAmount or info.bidAmount or 0
  -- u hromadného zboží (commodity) vrací hra cenu ZA KUS, u jednotlivých kusů cenu celé aukce
  local perUnit = qty > 1
  if id then
    local r = state.results[id]
    if r and r.kind == "item" then perUnit = false end
    for _, e in ipairs(DB.ledger or {}) do
      if e.kind == "post" and e.itemID == id and e.unit == amount then perUnit = true end
    end
  end
  -- u PRODANÉ aukce vrací hra celou částku (Incoming Amount), ne cenu za kus
  local sold = (info.status == 1) or (Enum and Enum.AuctionStatus and info.status == Enum.AuctionStatus.Sold)
  if sold then perUnit = false end
  local unit = info._unit or (perUnit and amount or amount / math.max(1, qty))
  local total = unit * qty
  local bought = id and lastBuyPrice(id)
  local cut = DATA.cut or 0.05
  b.icon:SetTexture(id and itemIcon(id) or 134400)
  b.cells.name:SetText(tx((id and qualityColor(id) or "") .. name .. "|r"))
  b.cells.qty:SetText(tostring(qty))
  b.cells.unit:SetText(coins(unit))
  -- nejlevnější nabídka na aukci teď (z „Obnovit ceny“ / hledání): zelená = jsi nejlevnější, červená = někdo je levnější
  local m = id and state.market[id]
  local col
  if not m then
    b.cells.market:SetText("|cff666666?|r")
  elseif not m.min then
    b.cells.market:SetText("|cff00ff00jen ty|r")
  else
    if m.min >= unit then
      col = "|cff00ff00"
    elseif bought and (m.min - 1) * (1 - cut) > bought then
      -- někdo je levnější, ale podstřelit ho (o 1c) by pořád bylo se ziskem -> oranžová (1.12.)
      col = "|cffffa020"
    else
      -- trh pod tvou nákupní cenou (po 5 %): zlevněním bys prodělal
      col = "|cffff6060"
    end
    b.cells.market:SetText(col .. coins(m.min) .. "|r")
  end
  -- o kolik: nejlevnější nabídka minus tvoje cena za kus (− = někdo je levnější o tolik)
  if col and not sold then
    local d = math.floor(m.min - unit + 0.5)
    b.cells.diff:SetText(d == 0 and "|cff00ff00=|r" or (col .. (d < 0 and "-" or "+") .. coins(math.abs(d)) .. "|r"))
  else
    b.cells.diff:SetText("")
  end
  b.cells.total:SetText(coins(total))
  b.cells.bought:SetText(bought and coins(bought) or "|cff666666?|r")
  if bought then
    local net = total * (1 - cut) - bought * qty
    b.cells.net:SetText((net >= 0 and "|cff00ff00+" or "|cffff6060-") .. coins(math.abs(net)) .. "|r")
  else
    b.cells.net:SetText("-")
  end
  -- prodaná aukce tu visí, dokud hra nepošle peníze; pak zmizí a peníze jsou ve schránce
  -- u prodané aukce je timeLeftSeconds čas do doručení peněz (hra ukazuje u „Sold“ např. 59m)
  -- krátké texty: sloupec Stav má jen 160 px (vpravo tlačítko Zrušit); u prodané aukce tlačítko
  -- není, tak se buňka roztáhne i přes jeho místo (29.11.: „peníze v p…“ se nevešlo)
  local soldTxt = "|cff00ff00PRODÁNO|r – přijde poštou"
  local left = info.timeLeftSeconds and (info.timeLeftSeconds - (GetTime() - (state.ownedAt or GetTime())))
  if sold and left and left <= 0 then
    soldTxt = "|cff00ff00PRODÁNO|r – v poště"
  elseif sold and left then
    local m = math.max(1, math.ceil(left / 60))
    soldTxt = string.format("|cff00ff00PRODÁNO|r – v poště za %s",
      m >= 60 and string.format("%dh%02dm", math.floor(m / 60), m % 60) or (m .. "m"))
  end
  b.cells.status:SetWidth(sold and 236 or 160)
  b.cells.status:SetText(tx(sold and soldTxt or fmtLeft(left and math.max(0, left))))
  b.itemID = id
  b.ownUnit, b.ownLeft, b.ownSold = unit, left, sold   -- pro graf po kliknutí (AHAdvisor_OwnSelect)
  if b.sel then
    local s = state.ownSel
    b.sel:SetShown(s ~= nil and s.id == id and s.unit == math.floor(unit + 0.5))
  end
  b.auctionID = info.auctionID   -- u sloučených řádků první z aukcí (po zrušení přijde na řadu další)
  if b.cancel then
    local can = not sold and info.auctionID ~= nil
    b.cancel:SetShown(can)
    if can then
      local armed = state.cancelArm == info.auctionID and GetTime() - (state.cancelArmT or 0) <= 5
      b.cancel:SetText(tx(armed and "|cffff4040Opravdu?|r" or "Zrušit"))
    end
  end
  return total, bought and bought * qty or nil, sold
end

-- Moje aukce: klik na řádek = graf ceny (místo souhrnných boxů) s tvou cenou a zbývající dobou aukce;
-- klik na stejný řádek nebo „Zpět na souhrn“ = zpět. Jen zobrazení.
function AHAdvisor_OwnSelect(row)
  local id = row and row.itemID
  if not id or not item(id) then return end   -- bez dat z PC (není v plánu) graf není
  local unit = math.floor((row.ownUnit or 0) + 0.5)
  local s = state.ownSel
  if s and s.id == id and s.unit == unit then
    state.ownSel = nil
  else
    -- zbývající doba aukce v době kliknutí (prodaná aukce už nevisí: bez úseku doby aukce)
    local left = (not row.ownSold) and row.ownLeft or nil
    state.ownSel = { id = id, unit = unit, endsAt = left and left > 0 and (time() + left) or nil }
  end
  AHAdvisor_Refresh()
end

-- tlačítko Zrušit v „Moje aukce“: 1. klik = „Opravdu?“ (5 s), 2. klik = zrušit jednu aukci.
-- Každé zrušení = tvůj klik; záloha propadne, item přijde poštou.
function AHAdvisor_CancelClick(row)
  local aid = row and row.auctionID
  if not aid or not C_AuctionHouse.CancelAuction then return end
  if state.cancelArm ~= aid or GetTime() - (state.cancelArmT or 0) > 5 then
    state.cancelArm, state.cancelArmT = aid, GetTime()
    if C_Timer and C_Timer.After then
      C_Timer.After(5.1, function() if state.open then AHAdvisor_Refresh() end end)
    end
    AHAdvisor_Refresh()
    return
  end
  state.cancelArm = nil
  if C_AuctionHouse.CanCancelAuction then
    local ok, can = pcall(C_AuctionHouse.CanCancelAuction, aid)
    if ok and can == false then
      P("tuhle aukci teď zrušit nejde (prodaná / má příhoz?)")
      AHAdvisor_Refresh()
      return
    end
  end
  AHAdvisor_TrackCancel(aid)
  local ok, err = pcall(C_AuctionHouse.CancelAuction, aid)
  if not ok then
    for i, c in ipairs(state.cancels or {}) do
      if c.auctionID == aid then table.remove(state.cancels, i) break end
    end
    P("zrušení se nepovedlo: " .. tostring(err))
  end
  queryOwned()
  AHAdvisor_Refresh()
end

local daySummary   -- definováno níž

-- „neviditelný řádek“ pro výpočty přes fillOwnRow
local dummyRow = { icon = { SetTexture = function() end }, cells = setmetatable({}, { __index = function()
  return { SetText = function() end, SetWidth = function() end } end }) }

-- stejné aukce (stejný item, cena za kus a stav) sloučit do jednoho řádku, např. 3× VOCE WELL za 2s70
local function groupOwned()
  local out, byKey = {}, {}
  for _, info in ipairs(state.owned or {}) do
    local total, _, sold = fillOwnRow(dummyRow, info)
    local qty = info.quantity or 1
    local unit = total / math.max(1, qty)
    local id = info.itemKey and info.itemKey.itemID
    local key = tostring(id) .. "|" .. math.floor(unit + 0.5) .. "|" .. tostring(sold)
    local g = byKey[key]
    if g then
      g._qty = g._qty + qty
      g._n = g._n + 1
      if info.timeLeftSeconds and (not g.timeLeftSeconds or info.timeLeftSeconds < g.timeLeftSeconds) then
        g.timeLeftSeconds = info.timeLeftSeconds
      end
    else
      g = {}
      for k, v in pairs(info) do g[k] = v end
      g._qty, g._unit, g._n, g._sold = qty, unit, 1, sold and true or false
      byKey[key] = g
      out[#out + 1] = g
    end
  end
  -- nahoře prodané (peníze na cestě), pak podle toho, kdy vyprší – nejdřív ty, které vyprší brzy
  table.sort(out, function(a, b)
    if a._sold ~= b._sold then return a._sold end
    local ta, tb = a.timeLeftSeconds or math.huge, b.timeLeftSeconds or math.huge
    if ta ~= tb then return ta < tb end
    return (a.auctionID or 0) < (b.auctionID or 0)
  end)
  return out
end

-- souhrn všech tvých aukcí: za kolik jsou vystavené, za kolik jsi je koupil a zisk po 5% poplatku
local function ownSummary()
  local cut = DATA.cut or 0.05
  local s = { open = 0, openCost = 0, openN = 0, sold = 0, soldCost = 0, soldN = 0, unknown = 0, qty = 0 }
  local dummy = dummyRow
  for _, info in ipairs(state.owned or {}) do
    local total, cost, sold = fillOwnRow(dummy, info)
    s.qty = s.qty + (info.quantity or 1)
    -- zisk jen z aukcí se známou nákupní cenou (soldK/openK = jejich hodnota)
    if sold then
      s.sold, s.soldN = s.sold + total, s.soldN + 1
      if cost then s.soldCost, s.soldK = s.soldCost + cost, (s.soldK or 0) + total else s.unknown = s.unknown + 1 end
    else
      s.open, s.openN = s.open + total, s.openN + 1
      if cost then s.openCost, s.openK = s.openCost + cost, (s.openK or 0) + total else s.unknown = s.unknown + 1 end
    end
  end
  -- čísla pro 3 přehledové boxy (po 5% poplatku aukce)
  s.openGet = s.open * (1 - cut)
  s.openProfit = (s.openK or 0) * (1 - cut) - s.openCost
  s.soldGet = s.sold * (1 - cut)
  s.soldProfit = (s.soldK or 0) * (1 - cut) - s.soldCost
  return s
end

local function signedCoins(v)
  return (v >= 0 and "|cff00ff00+" or "|cffff6060-") .. coins(math.abs(v)) .. "|r"
end

-- průměrná nákupní cena itemu za kus (ze všech nákupů v deníku)
local function avgBuyPrice(itemID)
  local q, c = 0, 0
  for _, e in ipairs(DB.ledger or {}) do
    if (e.kind == "buy" or e.kind == "vbuy") and e.itemID == itemID then q, c = q + (e.qty or 0), c + (e.qty or 0) * (e.unit or 0) end
  end
  return q > 0 and c / q or nil
end

-- dnešek: utraceno za nákupy, peníze z prodejů (z pošty, už po poplatku) a zisk z prodaných kusů
local function dayStats()
  local d = today()
  local st = { spent = 0, income = 0, profit = 0, sales = 0, unknown = 0 }
  for _, e in ipairs(DB.ledger or {}) do
    if e.day == d then
      if e.kind == "buy" then
        st.spent = st.spent + (e.qty or 0) * (e.unit or 0)
      elseif e.kind == "sale" then
        st.income = st.income + (e.money or 0)
        st.sales = st.sales + 1
        local avg = e.itemID and avgBuyPrice(e.itemID)
        -- e.money obsahuje vrácenou zálohu, zaplacenou už při vystavení -> do zisku nepatří
        if avg then st.profit = st.profit + (e.money or 0) - (e.deposit or 0) - avg * (e.qty or 0) else st.unknown = st.unknown + 1 end
      end
    end
  end
  return st
end

-- přehledové boxy v záložce Moje aukce + součtový řádek pod tabulkou
local ownBoxes, ownNote, ownSumRow = {}, nil, nil
-- Kdy se vrátit (jen zobrazení): pro každou visící aukci první hodina do jejího konce, kdy byl v aspoň
-- 2 ze 3 minulých dnů ve stejnou hodinu nejlevnější kus na aukci aspoň za tvou cenu (= nejspíš se prodá;
-- peníze dojdou poštou asi za hodinu), jinak čas vypršení (vystavit znovu / levněji). Vrací seznam
-- { t = čas kontroly, kind = "sale"|"exp", name } seřazený podle času.
function AHAdvisor_CheckPlan()
  local out = {}
  local endT = DATA.histEnd or 0
  local now = time()
  for _, g in ipairs(groupOwned()) do
    fillOwnRow(dummyRow, g)
    local id, unit, left, sold = dummyRow.itemID, dummyRow.ownUnit, dummyRow.ownLeft, dummyRow.ownSold
    local it = id and item(id)
    if it and not sold and left and left > 0 and unit then
      local h, n = it.hist or {}, #(it.hist or {})
      local saleT
      for j = 1, math.floor(left / 3600) do
        local T = now + j * 3600
        local ok = 0
        for k = 1, 3 do
          local i = n + math.floor((T - k * 86400 - endT) / 3600)
          if i >= 1 and i <= n and (h[i] or 0) >= unit then ok = ok + 1 end
        end
        if ok >= 2 then saleT = T; break end
      end
      if saleT then
        out[#out + 1] = { t = saleT + 3600, kind = "sale", name = it.name }
      else
        out[#out + 1] = { t = now + left, kind = "exp", name = it.name }
      end
    end
  end
  table.sort(out, function(a, b) return a.t < b.t end)
  return out
end

-- jeden řádek: nejbližší 2 časy kontroly (události do 30 min se sloučí), u každého co se stane
function AHAdvisor_CheckLine()
  local plan = AHAdvisor_CheckPlan()
  if #plan == 0 then return nil end
  local slots = {}
  for _, e in ipairs(plan) do
    local s = slots[#slots]
    if not s or e.t - s.t > 1800 then
      if #slots >= 2 then break end
      s = { t = e.t, sale = {}, exp = {} }
      slots[#slots + 1] = s
    end
    local list = s[e.kind]
    local short = e.name:gsub("^Waylaid Crate: ", "Crate: "):gsub("^Craftsman's Writ: ", "Writ: ")
    local dup = false
    for _, x in ipairs(list) do if x == short then dup = true end end
    if not dup then list[#list + 1] = short end
  end
  local parts = {}
  for _, s in ipairs(slots) do
    local what = {}
    if #s.sale > 0 then what[#what + 1] = "nejspíš prodáno " .. table.concat(s.sale, ", ") end
    if #s.exp > 0 then what[#what + 1] = "vyprší " .. table.concat(s.exp, ", ") end
    local day = (date("%d", s.t) ~= date("%d", time())) and "zítra " or ""
    parts[#parts + 1] = string.format("|cffffffff%s%s|r %s", day, date("%H:%M", s.t), table.concat(what, "; "))
  end
  return "|cff66ccffZkontroluj aukci:|r " .. table.concat(parts, "  ·  ")
end

local function fillOwnBoxes(head)
  local s = ownSummary()
  local ds = dayStats()
  -- součty všech aukcí (i těch odscrollovaných) pod sloupci Ks / Celkem / Koupeno / Čistě
  if ownSumRow then
    local c = ownSumRow.cells
    local n = s.openN + s.soldN
    c.name:SetText(tx(string.format("|cffffd200Součet (%d aukcí)|r", n)))
    c.qty:SetText("|cffffd200" .. s.qty .. "|r")
    c.total:SetText("|cffffd200" .. coins(s.open + s.sold) .. "|r")
    -- sloupec je „Koupeno/ks“ – součet nákupu tam nepatří (je v boxech „Koupeno za“ dole)
    c.bought:SetText("")
    c.net:SetText(signedCoins(s.openProfit + s.soldProfit))
    ownSumRow:SetShown(n > 0)
  end
  local data = {
    { title = string.format("Na aukci (%d)", s.openN),
      rows = { { "Koupeno za", coins(s.openCost) }, { "Prodám za", coins(s.openGet) },
               { "Zisk", signedCoins(s.openProfit) } } },
    { title = string.format("Prodáno – peníze na cestě (%d)", s.soldN),
      rows = { { "Koupeno za", coins(s.soldCost) }, { "Přijde", coins(s.soldGet) },
               { "Zisk", signedCoins(s.soldProfit) } } },
    -- dnešní den z deníku (zítra se sám přepne na zítřek)
    { title = "Dnes " .. date("%d.%m."),
      rows = { { "Utraceno za nákupy", coins(ds.spent) }, { "Přišlo z prodejů", coins(ds.income) },
               { "Zisk z prodaného", signedCoins(ds.profit) } } },
  }
  for i, box in ipairs(ownBoxes) do
    local d = data[i]
    box.title:SetText(tx(d.title))
    for j, r in ipairs(d.rows) do
      box.labels[j]:SetText(tx(r[1]))
      box.values[j]:SetText(r[2])
    end
  end
  -- pod kartami jen to podstatné: hláška (načítám / nic) a případně upozornění na neznámé ceny
  local lines = {}
  if head and head ~= "" then lines[#lines + 1] = head end
  -- kdy se vrátit: velkým písmem dole vedle Obnovit ceny (AHAdvisor_CheckFS), vidět i s grafem
  local okC, check = pcall(AHAdvisor_CheckLine)
  if AHAdvisor_CheckFS then
    AHAdvisor_CheckFS:SetText(tx(okC and check or ""))
    AHAdvisor_CheckFS:SetShown(okC and check ~= nil)
  end
  if s.unknown > 0 then
    lines[#lines + 1] = string.format("|cff888888%d aukcí bez známé nákupní ceny není v zisku započteno.|r", s.unknown)
  end
  if ds.sales == 0 and s.soldN + s.openN > 0 then
    lines[#lines + 1] = "|cff888888Prodeje se do „Dnes“ zapíšou, až otevřeš poštu.|r"
  end
  -- výprodej: aukce itemů, které se neprodávají (AHAdvisor_Clearance), dražší než nejlevnější cizí nabídka
  local names, seenC = {}, {}
  for _, info in ipairs(state.owned or {}) do
    local cid = info.itemKey and info.itemKey.itemID
    local m = cid and state.market[cid]
    -- cena za kus stejně jako v tabulce (hra vrací u komodit cenu za kus, u kusů za celou aukci)
    local total, _, sold = fillOwnRow(dummyRow, info)
    local unit = (total or 0) / math.max(1, info.quantity or 1)
    if cid and not seenC[cid] and not sold and item(cid) and m and m.min
        and unit > m.min and AHAdvisor_Clearance(cid) then
      seenC[cid] = true
      names[#names + 1] = item(cid).name
    end
  end
  if #names > 0 then
    lines[#lines + 1] = "|cffff9933Výprodej – neprodává se, visí nad trhem:|r " .. table.concat(names, ", ")
      .. " |cff888888(Zrušit, pak v Prodeji vystavit za cenu výprodeje)|r"
  end
  ownNote:SetText(tx(table.concat(lines, "\n")))
end

-- souhrn dne z deníku (nákupy, vystavení, prodeje z pošty)
daySummary = function()
  local d = today()
  local buyC, postV, saleM, saleN, expN = 0, 0, 0, 0, 0
  for _, e in ipairs(DB.ledger or {}) do
    if e.day == d then
      if e.kind == "buy" then buyC = buyC + (e.qty or 0) * (e.unit or 0)
      elseif e.kind == "post" then postV = postV + (e.qty or 0) * (e.unit or 0)
      elseif e.kind == "sale" then saleM = saleM + (e.money or 0); saleN = saleN + 1
      elseif e.kind == "expired" then expN = expN + 1 end
    end
  end
  return string.format("Dnes: nakoupeno za %s  ·  vystaveno za %s  ·  z prodejů přišlo %s (%d zpráv)  ·  neprodáno %d\n" ..
    "|cff888888Prodeje se zapíší, když otevřeš poštu. Celý deník na PC: python3 advise.py --ledger|r",
    coins(buyC), coins(postV), coins(saleM), saleN, expN)
end

-- itemy, které máš v bagu a PC k nim zná ceny (plán i itemy mimo plán – DATA.sell)
local sellListRaw
-- 3.12.: chyba při sestavení seznamu se ve hře neukáže -> zapsat do SavedVariables (DB.sellErr) a vrátit prázdný
local function sellList()
  local ok, res = pcall(sellListRaw)
  if ok then return res end
  if DB then DB.sellErr = { t = date("%Y-%m-%d %H:%M:%S"), err = tostring(res) } end
  return {}
end
function sellListRaw()
  -- projít bag jednou (itemů v DATA je stovky, bag má jen pár slotů)
  local list, seen, hidden = {}, {}, {}
  state.sellHidden = hidden
  -- 3.12.: diagnostika do SavedVariables (DB.sellDiag) – co hra o každém předmětu v bagu hlásí; jen při otevřené
  -- záložce Prodej a nejvýš jednou za 5 s. Přečte se na PC po /reload („logy si někam znamenej“).
  local now = GetTime and GetTime() or 0
  local diag = DB and now - (state.sellDiagT or -99) >= 5 and {} or nil
  if diag then state.sellDiagT = now end
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      local id = slotItemID(bag, slot)
      -- vázané na postavu (soulbound) na aukci dát nejdou -> nezobrazovat
      local info = id and C_Container and C_Container.GetContainerItemInfo and C_Container.GetContainerItemInfo(bag, slot)
      if diag and id and not diag[id] then
        local nm, _, q, _, _, _, _, _, _, _, _, cls = GetItemInfo(id)
        local cb
        if C_Item and C_Item.IsBound and ItemLocation and ItemLocation.CreateFromBagAndSlot then
          local okL, loc = pcall(ItemLocation.CreateFromBagAndSlot, ItemLocation, bag, slot)
          local okB, b = pcall(C_Item.IsBound, okL and loc or nil)
          cb = okB and tostring(b) or "err"
        end
        diag[id] = { bag = bag, slot = slot, name = nm, q = q, cls = cls, bound = info and info.isBound or false,
                     cbound = cb, data = item(id) ~= nil, made = AHAdvisor_MadeCost(id) ~= nil }
      end
      -- 3.12.: vyrobené boty/ramena chyběly, i když „Soulbound“ v tooltipu není -> vázanost ověřit i přes
      -- C_Item.IsBound (když to klient umí a řekne „ne“, věc vázaná není)
      if info and info.isBound and C_Item and C_Item.IsBound and ItemLocation and ItemLocation.CreateFromBagAndSlot then
        local okL, loc = pcall(ItemLocation.CreateFromBagAndSlot, ItemLocation, bag, slot)
        local okB, b = pcall(C_Item.IsBound, okL and loc or nil)
        if okL and okB and b == false then info = { stackCount = info.stackCount } end
      end
      -- i věci, ke kterým PC ceny neposlal (AHAdvisor_BagOnly) – Prodej ukazuje vždy všechno z bagu
      if id and not seen[id] and not (info and info.isBound) and (item(id) or AHAdvisor_BagOnly(id)) then
        seen[id] = true list[#list + 1] = id
      elseif id and not seen[id] then
        -- 3.12.: co v Prodeji chybí a proč (vyrobené boty „vůbec tam nejsou“) – jen vyrobené / nešedé věci
        seen[id] = true
        local nm, _, q, _, _, _, _, _, _, _, _, cls = GetItemInfo and GetItemInfo(id)
        local why = (info and info.isBound) and "vázané na postavu – na aukci nejde"
          or (not nm and "hra ještě nenačetla info, zkus za chvíli")
          or (q == 0 and "šedé – jen obchodníkovi") or (cls == 12 and "questový item") or nil
        -- vázané ukázat jen u vyrobených (vlastní výbava v bagu by to zahltila); šedé vůbec
        local made = AHAdvisor_MadeCost(id) ~= nil
        if why and (made or (q ~= 0 and not (info and info.isBound))) then
          hidden[#hidden + 1] = (nm or ("item " .. id)) .. " (" .. why .. ")"
          -- vyrobená věc chybí -> jednou za sezení i do chatu (řádek v detailu není vždy vidět)
          state.hiddenSaid = state.hiddenSaid or {}
          if made and not state.hiddenSaid[id] then
            state.hiddenSaid[id] = true
            P(string.format("Prodej: %s chybí – %s.", nm or ("item " .. id), why))
          end
        end
      end
    end
  end
  if diag then
    local shown = {}
    for _, id in ipairs(list) do shown[id] = true; if diag[id] then diag[id].shown = true end end
    DB.sellDiag = { t = date("%Y-%m-%d %H:%M:%S"), items = diag, n = #list, tab = state.tab }
  end
  -- 3.12.: vyrobené (deník výroby) nahoře – dřív v abecedě na další stránce, „vůbec tam nejsou“
  table.sort(list, function(a, b)
    local ma, mb = AHAdvisor_MadeCost(a) ~= nil, AHAdvisor_MadeCost(b) ~= nil
    if ma ~= mb then return ma end
    return item(a).name < item(b).name
  end)
  return list
end

AHAdvisor_SellList = sellList   -- pro AHAdvisor_Next (definovaný výš)

-- 3.12. („musím to mačkat jak idiot“): po vystavení se sám vybere další item v Prodeji a zjistí se jeho cena
-- (hledání = jen čtení). Až přijdou nabídky, vystavení se připraví -> další klik (řádek / velké tlačítko / A)
-- rovnou vystaví. Na 1 item = 1 klik; vystavuje pořád jen klik hráče.
function AHAdvisor_SellNext(fromId, tries)
  if not (state.open and state.tab == "sell") then return end
  if state.armed or (state.selected ~= fromId and state.pendingSell) then return end   -- hráč mezitím kliká jinde
  local list = sellList()
  local nxt, after = nil, false
  for _, id in ipairs(list) do
    if after and bagScan(id) > 0 then nxt = id; break end
    if id == fromId then after = true end
  end
  if not nxt then
    for _, id in ipairs(list) do if id ~= fromId and bagScan(id) > 0 then nxt = id; break end end
  end
  if not nxt then state.status = state.status .. "  Všechno vystaveno."; AHAdvisor_Refresh(); return end
  state.selected, state.mode = nxt, "sell"
  local r = freshResults(nxt)
  if r then
    actionSell(nxt, r)
  elseif canQuery() then
    state.pendingSell = nxt
    doSearch(nxt)
  elseif (tries or 0) < 8 and C_Timer and C_Timer.After then
    -- hra ještě nedovolí další hledání -> zkusit za chvíli
    C_Timer.After(0.5, function() AHAdvisor_SellNext(fromId, (tries or 0) + 1) end)
  end
  AHAdvisor_Refresh()
end

-- cena vystavení: s výsledky hledání (do 15 min) podle fronty před tebou (queuePrice),
-- jinak cíl pro zvolenou délku, nebo 1c pod živý trh, když je výš
local function plannedSellPrice(id)
  local it = item(id)
  local r = state.results[id]
  if r and GetTime() - r.t <= 900 then return (sellPrice(id, r.rows)) end
  -- právě vystaveno (výsledky se po vystavení zahodí kvůli novému hledání): do jejich příchodu ukazovat
  -- cenu posledního vystavení stejné délky, ať cena mezi kliky neskáče na odhad z plánu (30.11.)
  local lp = state.lastPost and state.lastPost[id]
  if lp and lp.hours == sellDuration(it) and GetTime() - lp.t <= 900 then return lp.price end
  local price = targetFor(it, sellDuration(it))
  local be = breakEven(id)
  if be and price < be then price = be end
  local m = state.market[id]
  -- bez živé ceny z aukce: poslední nejnižší cena ze staženého grafu (it.hist), ať cena není pod trhem
  local low = (m and m.min) or (not m and it.hist and it.hist[#it.hist] ~= 0 and it.hist[#it.hist]) or nil
  if low and low - 1 > price then price = low - 1 end
  -- výprodej: 1c pod trh, nejníž za nákupní cenu
  if low and AHAdvisor_Clearance(id) then price = math.max(be or 1, low - 1) end
  if not AHAdvisor_Clearance(id) and price < (it.sellFloor or 0) then price = it.sellFloor end   -- jako sellPrice
  if AHAdvisor_HighOn(id) then
    local hp = AHAdvisor_DrazPrice(id, sellDuration(it))
    if hp and hp > price then price = hp end
  end
  return price
end

-- komodita (vystaví se všechny kusy z bagu najednou) nebo kusový item (vystaví se jen 1 slot = jeho
-- stack, scrolly apod. po 1 ks)? Podle výsledků hledání, jinak podle hry; neznámé = komodita (jako dřív).
function AHAdvisor_IsCommodity(id, bag, slot)
  local r = state.results[id]
  if r and r.kind then return r.kind == "commodity" end
  if bag and slot and C_AuctionHouse and C_AuctionHouse.GetItemCommodityStatus and ItemLocation then
    local ok, st = pcall(function()
      return C_AuctionHouse.GetItemCommodityStatus(ItemLocation:CreateFromBagAndSlot(bag, slot))
    end)
    local E = Enum and Enum.ItemCommodityStatus
    if ok and st and E then
      if st == E.Item then return false end
      if st == E.Commodity then return true end
    end
  end
  return true
end

-- záloha kusového itemu přesně ze hry (CalculateItemDeposit na první kus v bagu – jen počítá); nil = nejde
function AHAdvisor_ItemDeposit(id, dur, qty)
  local f = C_AuctionHouse and C_AuctionHouse.CalculateItemDeposit
  if not (f and ItemLocation) then return nil end
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      if slotItemID(bag, slot) == id then
        local ok, v = pcall(function() return f(ItemLocation:CreateFromBagAndSlot(bag, slot), dur, qty) end)
        if ok and type(v) == "number" and v > 0 then return v end
        return nil
      end
    end
  end
end

-- diagnostika (jen čtení): umí hra GetItemCommodityStatus a co vrací pro věci v bagu? Zapíše do
-- DB.probe při otevření aukce; PC si to přečte ze SavedVariables. results = druh z hledání (pro srovnání).
function AHAdvisor_ProbeCommodity()
  local f = C_AuctionHouse and C_AuctionHouse.GetItemCommodityStatus
  local E = Enum and Enum.ItemCommodityStatus
  local p = { t = date("%Y-%m-%d %H:%M"), hasFunc = f ~= nil, hasEnum = E ~= nil, items = {} }
  if E then p.enum = { Unknown = E.Unknown, Item = E.Item, Commodity = E.Commodity } end
  local seen = {}
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      local id = slotItemID(bag, slot)
      if id and not seen[id] then
        seen[id] = true
        local e = { id = id, stack = slotCount(bag, slot) }
        if f and ItemLocation then
          local ok, st = pcall(function() return f(ItemLocation:CreateFromBagAndSlot(bag, slot)) end)
          e.ok, e.status = ok, ok and st or tostring(st)
        end
        p.items[#p.items + 1] = e
        if #p.items >= 40 then break end
      end
    end
  end
  DB.probe = p
end

-- kolik kusů se JEDNÍM vystavením opravdu vystaví (na kolik máš zálohu), kolik ta záloha stojí a kolik
-- kusů máš v bagu celkem. Kusový item = jen první slot (30.11.: tlačítko psalo 7 ks, vystavil se 1).
-- kolik kusů vystavit jedním klikem: komodita = vše; kusová věc, která se nestackuje (rukavice…), = všechny stejné
-- kusy naráz (hra z nich udělá víc aukcí, stejně jako pole Quantity v jejím okně; 3.12.: dřív po jednom);
-- kusová ve stacku = ten stack. Vrací qty, stack (kusů v jedné aukci).
function AHAdvisor_PostQty(id, bag, slot, count, first, commodity)
  if commodity then return count, count end
  if (first or 0) == 1 and count > 1 then
    local n = count
    local ok, loc = pcall(function() return ItemLocation:CreateFromBagAndSlot(bag, slot) end)
    local avail = ok and loc and C_AuctionHouse and C_AuctionHouse.GetAvailablePostCount
      and FH.pc(C_AuctionHouse.GetAvailablePostCount, loc)   -- (lokální pc je definované až níž)
    if type(avail) == "number" and avail >= 1 then n = math.min(n, avail) end
    return n, 1
  end
  return first or 0, first or 0
end

function AHAdvisor_SellQtyDep(id)
  local it = item(id)
  if not it then return 0, 0, 0 end
  local count, bag, slot, first = bagScan(id)
  local qty = AHAdvisor_PostQty(id, bag, slot, count, first, AHAdvisor_IsCommodity(id, bag, slot))
  local q, dep = AHAdvisor_DepositFit(id, sellDuration(it), qty, GetMoney())
  return q, dep, count
end

local function fillSellRow(b, id)
  local it = item(id)
  local count = bagScan(id)
  local dur = sellDuration(it)
  local a = state.armed
  local price = (a and a.kind == "sell" and a.itemID == id) and a.price or plannedSellPrice(id)
  local cut = DATA.cut or 0.05
  local dep = AHAdvisor_Deposit(id, dur, count) / math.max(1, count)   -- záloha na 1 ks (aspoň 1c za aukci)
  local bought, bkind = lastBuyPrice(id)
  -- 3.12.: vyrobené (deník výroby z modulu Profese) = „nákupní cena“ je cena materiálu; jen zobrazení a zisk
  -- (minimum prodeje / automatické Dráž se řídí dál jen nákupy – výrobky ze skillu se prodávají i se ztrátou)
  if not bought then
    local mc = AHAdvisor_MadeCost(id)
    if mc then bought, bkind = mc, "craft" end
  end
  b.icon:SetTexture(itemIcon(id))
  b.cells.name:SetText(tx((AHAdvisor_Clearance(id) and "|cffff9933výprodej|r " or "") .. qualityColor(id) .. it.name .. "|r"
    .. AHAdvisor_HistIcon(id)))
  b.cells.bag:SetText("|cffffffff" .. count .. "|r")
  -- nekoupené (v deníku není nákup) = nasbírané / vyrobené, ne „nevím“
  -- od obchodníka: zapsaný nákup („obch. 10c“), jinak materiál, který obchodník prodává (nákup před 3.12.
  -- se nezapisoval) -> šedě odhad z jeho ceny; jen zobrazení, minimum prodeje počítá jen se zapsaným nákupem
  local vs = not bought and DB.vendor and DB.vendor[id]
  b.cells.bought:SetText(tx(bought and ((bkind == "vbuy" and "obch. " or bkind == "craft" and "vyrob. " or "") .. coins(bought))
    or (vs and vs.p and ("|cff888888obch.? " .. coins(vs.p) .. "|r")) or "|cff888888nasbíráno|r"))
  local m = state.market[id]
  b.cells.market:SetText(m and (m.min and coins(m.min) or "nic") or ((it.snapP10 or 0) > 0 and ("|cff808080~" .. money(it.snapP10) .. "|r") or "?"))
  -- šance prodeje za tuhle cenu a délku podle minulých 3 dnů: „0/3 dní“ červeně = neprodá se
  local sold, days = AHAdvisor_SellChance(id, price, dur)
  local noChance = sold == 0
  -- druhý řádek: režim ceny (klik přepne); „dráž“ zlatě
  -- „dráž“ jen když opravdu zvedla cenu (Dráž pod normální cenou se nepoužije)
  local hpRow = AHAdvisor_HighOn(id) and AHAdvisor_DrazPrice(id, dur)
  local high = hpRow and hpRow >= price
  b.cells.price:SetText(tx(((price < (it.sellFloor or 0) or noChance) and ("|cffff6060" .. coins(price) .. "|r") or coins(price))
    .. (high and "\n|cffffd200dráž|r"
      or ((it.sellFloor or 0) > 0 and price == it.sellFloor and m and m.min and m.min < price) and "\n|cffff9933minimum|r"
      or "\n|cff888888normální|r")))
  b.durBtn:SetText(tx(sold and (dur .. "h\n" .. AHAdvisor_ChanceColor(sold, days) .. sold .. "/" .. days .. " dní|r") or (dur .. "h")))
  -- 4.12.: obchodník dá víc než aukce (po poplatku a riziku propadlé zálohy) -> řekne to tlačítko
  local vendBetter, vendUnit = AHAdvisor_VendorBetter(id, price, dep, sold, days)
  -- čistě = při prodeji: záloha se s penězi z prodeje vrátí (pošta: money = prodej − 5 % + záloha),
  -- propadne jen když se neprodá; ukazuje ji tlačítko VYSTAVIT (30.11.: Prodej ji odečítal, Moje aukce ne)
  dep = 0
  if bought then
    local net = price * (1 - cut) - dep - bought
    local col = net > 0 and "|cff00ff00" or "|cffff6060"
    b.cells.net:SetText(col .. coins(math.abs(net)) .. (net < 0 and " ztráta" or "") .. "|r")
    b.cells.total:SetText(col .. coins(math.abs(net * count)) .. "|r")
  else
    -- nekoupené (nasbírané / vyrobené, 2.12.): dostaneš celou cenu po poplatku; dřív „… bez nák.“ useknuté
    -- a Celkem „-“
    local net = price * (1 - cut)
    b.cells.net:SetText("|cff00ff00" .. coins(net) .. "|r")
    b.cells.total:SetText("|cff00ff00" .. coins(net * count) .. "|r")
  end
  -- věc bez cen z PC (AHAdvisor_BagOnly): cenu známe, jen když ji teď prodává i někdo jiný
  if it.bagOnly and not (m and m.min) and (it.sellTarget or 0) <= 0 then
    b.cells.price:SetText(m and "|cff888888nikdo|r" or "|cff888888?|r")
    b.cells.net:SetText("-")
    b.cells.total:SetText("-")
  end
  local armedHere = a and a.kind == "sell" and a.itemID == id
  -- na tlačítku rovnou kolik kusů vystaví a kolik stojí záloha (platí se hned při vystavení)
  local q, depTot, inBag = AHAdvisor_SellQtyDep(id)
  if armedHere then q, depTot = a.qty, AHAdvisor_Deposit(id, a.hours or dur, a.qty) end
  local depTxt = q > 0 and ("\n|cffffffffzáloha " .. coins(depTot) .. "|r") or "\n|cffff6060nemáš na zálohu|r"
  if vendBetter and not armedHere then
    depTxt = "\n|cffff9933lepší u obchodníka " .. coins(vendUnit) .. "/ks|r"
  end
  local ofTxt = (q > 0 and (inBag or 0) > q) and (" (z " .. inBag .. ")") or ""
  if armedHere then
    b.actBtn:SetText(tx("|cffffd200POTVRDIT " .. q .. " ks|r" .. ofTxt .. depTxt))
  elseif state.pendingSell == id then
    b.actBtn:SetText("...")
  else
    b.actBtn:SetText(tx((q > 0 and ("VYSTAVIT " .. q .. " ks" .. ofTxt) or "VYSTAVIT") .. depTxt))
  end
  b.sel:SetShown(id == state.selected)
  b.itemID = id
end

-- ===== tvoje historie s itemem (z deníku, 1.12.) =====
-- Kolikrát / kolik kusů jsi koupil, kolik se prodalo, čistý zisk z prodaných kusů (příjem po poplatku,
-- bez vrácené zálohy − průměrná nákupní cena) a kolikrát aukce vypršela / zrušil jsi ji. Jako souhrn
-- deníku na PC (ledger.report). Materiál na profese („matbuy“) se nepočítá. nil = s itemem nic.
local histCache = { t = -1 }
function AHAdvisor_ItemHistory(id)
  local now = GetTime()
  if now - histCache.t > 2 or histCache.n ~= #(DB and DB.ledger or {}) then
    histCache = { t = now, n = #(DB and DB.ledger or {}), v = {} }
  end
  local c = histCache.v[id]
  if c ~= nil then return c or nil end
  local it = item(id)
  local name = it and it.name
  local h = { buys = 0, bq = 0, bc = 0, sq = 0, sm = 0, exp = 0, posts = 0 }
  for _, e in ipairs((DB and DB.ledger) or {}) do
    if e.itemID == id or (not e.itemID and name and e.name == name) then
      local q = e.qty or 0
      if e.kind == "buy" then
        h.buys, h.bq, h.bc = h.buys + 1, h.bq + q, h.bc + q * (e.unit or 0)
      elseif e.kind == "sale" then
        -- příjem: hrubá cena − poplatek; bez hrubé ceny peníze z pošty − vrácená záloha
        local inc = e.gross and (e.gross - (e.cut or math.floor(e.gross * (DATA.cut or 0.05) + 0.5)))
          or ((e.money or 0) - (e.deposit or 0))
        h.sq, h.sm = h.sq + q, h.sm + inc
      elseif e.kind == "expired" or e.kind == "cancel" then
        h.exp = h.exp + 1
      elseif e.kind == "post" then
        h.posts = h.posts + 1
      end
    end
  end
  if h.buys == 0 and h.sq == 0 and h.exp == 0 and h.posts == 0 then histCache.v[id] = false return nil end
  if h.bq > 0 and h.sq > 0 then
    local avg = h.bc / h.bq
    h.profit = h.sm - avg * h.sq
    h.perUnit = h.profit / h.sq
  end
  histCache.v[id] = h
  return h
end

-- ikonka za názvem v tabulce: zelená = minule zisk, červená = ztráta nebo se jen vracelo neprodané
function AHAdvisor_HistIcon(id)
  local h = AHAdvisor_ItemHistory(id)
  if not h then return "" end
  if h.profit and h.profit > 0 then return " |TInterface\\RaidFrame\\ReadyCheck-Ready:14:14|t" end
  if (h.profit and h.profit < 0) or (h.sq == 0 and h.exp > 0) then return " |TInterface\\RaidFrame\\ReadyCheck-NotReady:14:14|t" end
  return ""
end

-- řádek do detailu
function AHAdvisor_HistLine(id)
  local h = AHAdvisor_ItemHistory(id)
  if not h then return "|cff888888Tvoje historie: s tímhle itemem jsi zatím neobchodoval.|r" end
  local parts = {}
  if h.buys > 0 then parts[#parts + 1] = string.format("koupeno %d× (%d ks)", h.buys, h.bq)
  elseif h.posts > 0 then parts[#parts + 1] = string.format("nekupoval jsi, vystaveno %d×", h.posts) end
  if h.sq > 0 then
    if h.profit then
      parts[#parts + 1] = string.format("prodáno %d ks → %s %s|r (%s%s/ks)", h.sq,
        h.profit >= 0 and "|cff40ff40zisk" or "|cffff6060ztráta", (h.profit >= 0 and "+" or "") .. coins(h.profit),
        h.perUnit >= 0 and "+" or "", coins(h.perUnit))
    else
      parts[#parts + 1] = string.format("prodáno %d ks", h.sq)
    end
  elseif h.buys > 0 then
    parts[#parts + 1] = "zatím nic neprodáno"
  end
  if h.exp > 0 then parts[#parts + 1] = string.format("|cffff9933%d× neprodáno|r", h.exp) end
  return "|cff66ccffTvoje historie:|r " .. table.concat(parts, "  ·  ")
end

-- ===== zjednodušený detail (1.12.) =====
-- Nahoře velkým písmem: co to je a co teď (KUP / VYSTAVIT s čísly, nebo proč ne). Pod tím 1–3 krátké
-- řádky. Všechny podrobnosti (fronta, zálohy, jiné délky…) až po tlačítku „Víc“ (state.detailMore).
-- Vrací big (text velkým písmem), small (seznam řádků).
function AHAdvisor_DetailSummary(id, selling)
  local it = item(id)
  if not it then return "", {} end
  local small = {}
  local tag = inPlan(id) and "|cff00ff00v plánu|r"
    or (it.blocked and "|cffff6060mimo nákup|r") or "|cff888888mimo plán|r"
  local head = string.format("%s%s|r   %s", qualityColor(id), it.name, selling and "" or tag)
  local verdict
  local a = state.armed
  local pctf = function(x) return math.floor((x or 0) * 100 + 0.5) end
  if selling then
    local dur = sellDuration(it)
    local price = plannedSellPrice(id)
    local q, depTot, inBag = AHAdvisor_SellQtyDep(id)
    local bought = lastBuyPrice(id) or AHAdvisor_MadeCost(id)   -- vyrobené: cena materiálu (3.12.)
    local net = bought and (price * (1 - (DATA.cut or 0.05)) - bought) or nil
    head = head .. string.format("|cffaaaaaav bagu %d ks|r", inBag or 0)
    if a and a.kind == "sell" and a.itemID == id then
      verdict = string.format("|cffffd200POTVRĎ:|r vystavit %d ks za %s/ks na %dh – klikni VYSTAVIT znovu", a.qty, coins(a.price), a.hours)
    elseif it.bagOnly and not (state.market[id] and state.market[id].min) and (it.sellTarget or 0) <= 0 then
      verdict = state.market[id] and "|cffff6060Teď ne:|r nikdo jiný to neprodává – nevím, za kolik"
        or "|cff888888Cena teď ? – klikni Obnovit ceny|r"
    elseif q < 1 then
      verdict = "|cffff6060Teď ne:|r nemáš na zálohu"
    else
      verdict = string.format("VYSTAVIT %d ks za |cffffffff%s|r/ks na %dh%s", q, coins(price), dur,
        net and (net >= 0 and string.format("  →  čistě |cff40ff40+%s|r/ks", coins(net))
          or string.format("  →  |cffff6060proděláš %s/ks|r", coins(-net)))
        -- nasbírané: dostaneš celou cenu po 5 % poplatku
        or string.format("  →  dostaneš |cff40ff40%s|r", coins(price * (1 - (DATA.cut or 0.05)) * q)))
    end
    local sold, days = AHAdvisor_SellChance(id, price, dur)
    local ahead = unitsAhead(id, price)
    if it.bagOnly then
      small[#small + 1] = (it.sellTarget or 0) > 0
        and string.format("|cff888888PC k tomu nemá historii cen – cena podle fronty před tebou a obvyklé ceny %s (forever-ah), nejníž za tvou nákupní cenu.|r", coins(it.sellTarget))
        or "|cff888888PC k tomu nemá ceny – cena = 1c pod nejlevnější cizí nabídkou, nejníž za tvou nákupní cenu.|r"
    end
    -- „Dráž“: zapnutá -> co to znamená; vypnutá a špičky výrazně nad cenou -> tip (2.12.)
    local hp, why, hs, hd = AHAdvisor_DrazPrice(id, dur)
    if AHAdvisor_HighOn(id) then
      small[#small + 1] = hp and hp >= price
        and string.format("|cffffd200Cena Dráž%s:|r %s – %s, prodalo by se %d z %d dní. Když propadne, příště normální. Klik na cenu = normální.",
          (state.sellHigh and state.sellHigh[id]) and ""
            or (DB.sellMode == "high" and " (nastavení: vždy dráž)" or " (nasbíráno – automaticky)"), coins(hp), why, hs, hd)
        or "|cffffd200Cena Dráž:|r vyšší cena by se podle dat neprodala – normální cena."
    elseif hp and hp >= price * 1.15 then
      small[#small + 1] = string.format("|cffffd200Tip:|r Dráž %s (%s, prodalo by se %d z %d dní) – klik na cenu.", coins(hp), why, hs, hd)
    end
    small[#small + 1] = string.format("Za tuhle cenu by se v posledních dnech prodalo: %s  ·  před tebou: %s  ·  záloha %s",
      days and days > 0 and ((sold == 0 and "|cffff6060" or (sold * 2 >= days and "|cff40ff40" or "|cffffd200"))
        .. sold .. " z " .. days .. " dní|r") or "?",
      ahead == nil and "? (klikni na řádek)" or (ahead == 0 and "|cff40ff40nikdo|r" or (ahead .. " ks")),
      coins(depTot or 0))
    if AHAdvisor_Clearance(id) then
      small[#small + 1] = "|cffff9933Výprodej:|r neprodává se – cena 1c pod nejlevnější, nejníž za nákupní cenu"
    end
  else
    local m = state.market[id]
    local want = wantUnits(id)
    local eq, et = buyEstimate(id, want)
    local rn = AHAdvisor_RealNet(id)
    local o = bestOption(it)
    local netU = rn or (o and o.net) or 0
    if a and a.itemID == id and (a.kind == "buy-item" or (a.kind == "buy-commodity" and a.ready)) then
      verdict = string.format("|cff40ff40KOUPIT %d ks za %s|r – cena ověřená, klikni KUP", a.qty or 1, coins(a.total or a.buyout or 0))
    elseif not (m and m.min) then
      verdict = "|cff888888Cena teď ? – klikni Obnovit ceny|r"
    elseif AHAdvisor_Loss(id) then
      verdict = "|cffff6060Teď ne:|r koupil bys se ztrátou"
    elseif m.min > it.buyLimit then
      local nh = AHAdvisor_NextCheap(it)
      verdict = string.format("|cffff6060Teď ne:|r drahé – teď %s, kupuj do %s%s", coins(m.min), coins(it.buyLimit),
        nh and string.format("  ·  obvykle levně kolem %d:00", nh) or "")
    elseif want <= 0 or eq <= 0 then
      verdict = "|cffff6060Teď ne:|r nemáš peníze nebo už máš dnešní maximum"
    elseif expectedTotal(it, id) < AHAdvisor_MinProfit() then
      verdict = string.format("|cffff6060Teď ne:|r zisk %s je pod tvým minimem %s", coins(expectedTotal(it, id)), coins(AHAdvisor_MinProfit()))
    elseif not AHAdvisor_RoiOk(id) then
      verdict = string.format("|cffff6060Teď ne:|r výnos +%d %% je pod tvým minimem %d %%", pctf(AHAdvisor_Roi(id)), pctf(AHAdvisor_MinRoi()))
    else
      verdict = string.format("KUP %d ks za |cffffffff%s|r  →  prodáš za ~%s/ks (%dh)  →  zisk |cff40ff40~%s|r",
        eq, coins(et), coins(it.sellTarget), it.duration or 24, coins(eq * netU))
    end
    local ahead = aheadAfterBuy(id)
    -- záloha zvlášť: v zisku není (při prodeji se vrátí), propadne jen u neprodané aukce
    small[#small + 1] = string.format("Prodá se: %s%s%s/ks|r  ·  neprodá se: |cffff6060-%s/ks|r (záloha)",
      netU >= 0 and "|cff40ff40" or "|cffff6060", netU >= 0 and "+" or "-", coins(math.abs(netU)),
      coins(math.ceil(AHAdvisor_DepUnit(id))))
    small[#small + 1] = string.format("Výnos +%d %%  ·  vyšlo %d %% dní  ·  před tebou při prodeji: %s",
      pctf(AHAdvisor_Roi(id)), pctf(it.hit), ahead == nil and "? (klikni na řádek)"
        or (ahead == 0 and "|cff40ff40nikdo|r" or (ahead .. " ks")))
    -- proč tolik kusů (jen když je co kupovat: cena pod limitem)
    if m and m.min and m.min <= it.buyLimit then small[#small + 1] = AHAdvisor_QtyWhy(id, true) end
    local onAH = onAuction(id)
    local count = bagScan(id)
    if onAH > 0 or count > 0 then
      small[#small + 1] = string.format("|cff66ccffUž máš:|r %d ks na aukci  ·  %d v bagu", onAH, count)
    end
    if state.buyWhenLine then small[#small + 1] = state.buyWhenLine end
  end
  table.insert(small, 2, AHAdvisor_HistLine(id))   -- hned pod hlavními čísly
  if state.status ~= "" then small[#small + 1] = "|cffffffff" .. state.status .. "|r" end
  if selling and AHAdvisor_SellHiddenLine() then small[#small + 1] = AHAdvisor_SellHiddenLine() end
  small[#small + 1] = "|cff888888Podrobnosti: tlačítko Víc dole.|r"
  return head .. "\n" .. verdict, small
end

-- detail: velké písmo nahoře (AHAdvisor_DetailBig) a pod ním drobnější řádky (detail); bez velkého
-- textu (ostatní záložky, graf) je detail na původním místě
function AHAdvisor_DetailLayout(big)
  local fs = AHAdvisor_DetailBig
  if not fs or not detail then return end
  local dTop = 72 + HEAD_H + 8 + MAX_ROWS_UI * ROW_H
  detail:ClearAllPoints()
  if big and big ~= "" then
    fs:SetText(tx(big))
    fs:Show()
    detail:SetPoint("TOPLEFT", fs, "BOTTOMLEFT", 0, -6)
    detail:SetPoint("TOPRIGHT", fs, "BOTTOMRIGHT", 0, -6)
  else
    fs:SetText("")
    fs:Hide()
    detail:SetPoint("TOPLEFT", 60, -(dTop + 8))
    detail:SetPoint("TOPRIGHT", -10, -(dTop + 8))
  end
end

-- velké tlačítko dole: vždy řekne, co udělá s vybraným itemem (hodí se na tlačítko Decku)
local function mainActionLabel()
  local id = state.selected
  local it = id and item(id)
  if not it then return "Vyber item v tabulce" end
  local a = state.armed
  local short = it.name:gsub("^Waylaid Crate: ", "Crate: ")
  if state.tab == "own" then return "Obnovit moje aukce" end
  if state.tab == "sell" then
    -- 2 řádky: co se stane (velké) / podrobnosti; tlačítko je široké jen ~460 (2.12.: přetékalo)
    if a and a.kind == "sell" and a.itemID == id then
      return string.format("|cffffd200POTVRDIT|r vystavení %d ks za %s\nzáloha %s", a.qty, money(a.price),
        money(AHAdvisor_Deposit(id, a.hours or sellDuration(it), a.qty)))
    end
    if state.pendingSell == id then return "Zjišťuji cenu…" end
    local q, depTot, inBag = AHAdvisor_SellQtyDep(id)
    if q < 1 then return "|cffaaaaaaNemáš na zálohu|r\n" .. short end
    local dur = sellDuration(it)
    local sold, days = AHAdvisor_SellChance(id, plannedSellPrice(id), dur)
    local line2 = sold == 0 and string.format("|cffff4040%dh za tuhle cenu: 0/%d dní by se prodalo|r", dur, days) or short
    return string.format("VYSTAVIT %d ks%s  ·  záloha %s\n%s", q, (inBag or 0) > q and (" (z " .. inBag .. ")") or "",
      money(depTot), line2)
  end
  if a and a.itemID == id and (a.kind == "buy-item" or (a.kind == "buy-commodity" and a.ready)) then
    return string.format("|cff40ff40KOUPIT|r %d ks za %s\n(cena ověřená)", a.qty, money(a.total or a.buyout or 0))
  end
  if state.pendingBuy == id or (a and a.itemID == id and a.kind == "buy-commodity") then return "Zjišťuji cenu…" end
  local m = state.market[id]
  if m and (m.min == nil or m.min > it.buyLimit) then
    return "|cffaaaaaaDrahé – čekej|r\n(klik = zkontrolovat cenu)"
  end
  return "KOUPIT\n" .. short
end

function AHAdvisor_Main()
  if state.tab == "own" then queryOwned(); AHAdvisor_Refresh(); return end
  if state.tab == "prof" then AHAdvisor_ProfMain(); return end
  if state.tab == "set" then return end
  local id = state.selected
  if not id then return end
  if state.tab == "sell" then AHAdvisor_RowSell(id) else AHAdvisor_RowBuy(id) end
end

function AHAdvisor_SetTab(tab)
  state.tab = tab
  state.mode = (tab == "sell") and "sell" or "buy"
  if state.armed then
    if state.armed.kind == "buy-commodity" or state.armed.kind == "prof-commodity" then
      pcall(C_AuctionHouse.CancelCommoditiesPurchase)
    end
    state.armed = nil
  end
  if tab == "sell" then
    local list = sellList()
    if not (state.selected and bagScan(state.selected) > 0) then state.selected = list[1] end
  elseif tab == "own" then
    queryOwned()     -- 1 dotaz (jen čtení) na tvoje aukce
  end
  state.status = ""
  AHAdvisor_Refresh()
  -- ceny, které tahle záložka potřebuje a nemá (nebo jsou starší než 5 min) – jen čtení (2.12.)
  if state.open and tab ~= "set" then AHAdvisor_Prices(true) end
end

-- tlačítko „Jen koupitelné“ (DB.buyableTop): zapnuto = zelené s počtem skrytých, vypnuto = šedé „vše“
function AHAdvisor_TopBtnText(buying)
  local b = AHAdvisor_TopBtn
  if not b then return end
  b:SetShown(buying and true or false)
  -- zapnuto: jen řádky s KUP (itemList), druhý řádek = kolik se jich schovalo; vypnuto: vše
  if DB and DB.buyableTop == false then
    b:SetText(tx("|cff999999Zobrazeno: vše|r\n|cff888888klik = jen koupitelné|r"))
  else
    b:SetText(tx("|cff40ff40Jen koupitelné|r\n|cff888888skryto " .. (state.hiddenN or 0) .. " – klik = vše|r"))
  end
  local mb = AHAdvisor_MinBtn
  if mb then
    mb:SetShown(buying and true or false)
    local v = AHAdvisor_MinProfit()
    mb:SetText(tx("Min. zisk\n" .. (v > 0 and ("|cffffffff" .. coins(v) .. "|r") or "|cff888888žádný|r")))
  end
  local rb = AHAdvisor_RoiBtn
  if rb then
    rb:SetShown(buying and true or false)
    local r = math.floor(AHAdvisor_MinRoi() * 100 + 0.5)
    rb:SetText(tx("Min. výnos\n" .. (r > 0 and ("|cffffffff" .. r .. " %|r") or "|cff888888žádný|r")))
  end
end

-- čára mezi koupitelnými a ostatními: nad prvním „ostatním“ řádkem, když nad ním je koupitelný
function AHAdvisor_RowSep(b, list, i)
  local grp = (DB and DB.buyableTop ~= false) and state.buyable or nil
  local id, prev = list[i], list[i - 1]
  b.sep:SetShown((grp and id and prev and grp[prev] and not grp[id]) and true or false)
end

-- ===== kdy přijít nakoupit (1.12.; 3.12. podle toho, kolik peněz v tu hodinu utratíš) =====
-- Z it.cheapAt (PC: v kolika % z posledních dnů byla v tu hodinu nejnižší cena pod limitem): pro každou
-- hodinu dalších 24 h se peníze rozdělí jako při nákupu – mezi itemy levné v tu hodinu (šance aspoň 50 %),
-- s Výnosem a ziskem nad hranicí (Min. výnos / Min. zisk), od nejlepšího Výnosu, každému max. kolik trh
-- unese. Peníze = víc z: co máš teď k utracení / rozpočet z PC (zlato + zboží v aukci), protože do příchodu
-- se aukce prodají. Nejlepší 2 hodiny (nejvíc utracených peněz × šance, pak zisk) aspoň 3 h od sebe.
-- Vrací sloupce + krátký text, nebo nil (málo dat). Jen počítá z dat, nic neposílá.
-- itemy, které vůbec připadají v úvahu (Výnos, zisk, kolik dnes ještě unese), seřazené podle Výnosu –
-- spočítané jednou pro všech 24 hodin (3.12.: počítat to v každé hodině zvlášť trvalo ~0,9 s a sekalo UI)
function AHAdvisor_BuyWhenCands()
  local cand = {}
  for id, it in pairs(DATA.items or {}) do
    if it.cheapAt and (it.buyLimit or 0) > 0 and worthIt(it) and AHAdvisor_RoiOk(id) then
      local en = expNet(it)
      local room = (it.maxUnits or it.units or 1) - boughtToday(id)
      if en > 0 and room >= 1 then
        cand[#cand + 1] = { id = id, it = it, roi = AHAdvisor_Roi(id), en = en, room = room }
      end
    end
  end
  table.sort(cand, function(a, b) if a.roi ~= b.roi then return a.roi > b.roi end return a.id < b.id end)
  return cand
end

function AHAdvisor_BuyWhenSlot(hh, money, cand)
  cand = cand or AHAdvisor_BuyWhenCands()
  local minProfit = AHAdvisor_MinProfit()
  local left, spent, v, prof, names = money, 0, 0, 0, {}
  for _, c in ipairs(cand) do
    local it = c.it
    local p = it.cheapAt[hh + 1] or 0
    local u = p >= 50 and math.min(c.room, math.floor(left / it.buyLimit)) or 0
    if u >= 1 and u * c.en >= minProfit then
      local cost = u * it.buyLimit
      left, spent = left - cost, spent + cost
      v = v + cost * p / 100
      prof = prof + u * c.en * p / 100
      names[#names + 1] = { name = (it.name or "?"):gsub("^Waylaid Crate: ", "Crate: "), p = p, w = cost }
    end
  end
  return spent, v, prof, names
end

-- 4.12.: peníze pro „Kdy přijít nakoupit“ = jen to, co jistě máš: u sebe (bez rezervy) + PRODANÉ aukce, které
-- ještě visí v Moje aukce (peníze přijdou poštou, po 5% poplatku) + zlato ve schránce (naposled viděné).
-- Neprodané aukce ani ostatní postavy ne (dřív rozpočet z PC = vše na aukci za nákupní cenu -> „utratíš 61g“).
function AHAdvisor_SoldPending()
  local sum = 0
  for _, info in ipairs(state.owned or {}) do
    local sold = (info.status == 1) or (Enum and Enum.AuctionStatus and info.status == Enum.AuctionStatus.Sold)
    if sold then sum = sum + (info.buyoutAmount or info.bidAmount or 0) end
  end
  return math.floor(sum * (1 - (DATA.cut or 0.05)))
end

-- zlato ve schránce této postavy (MAIL_INBOX_UPDATE); po vybrání peněz se přepočítá na 0
function AHAdvisor_InboxGold()
  if not (DB and GetInboxNumItems) then return end
  local sum = 0
  for i = 1, (GetInboxNumItems() or 0) do
    local m = select(5, GetInboxHeaderInfo(i))
    if type(m) == "number" then sum = sum + m end
  end
  DB.inboxGold = DB.inboxGold or {}
  DB.inboxGold[myGUID() or "?"] = sum
end

function AHAdvisor_BuyMoney()
  local have = AHAdvisor_Spendable()
  local mail = (DB and DB.inboxGold and DB.inboxGold[myGUID() or "?"]) or 0
  local sold = AHAdvisor_SoldPending()
  return have + mail + sold, have, mail, sold
end

-- výsledek se drží 30 s (Refresh běží často); přepočet hned, když se změní hodina, peníze nebo filtry
local buyWhenCache = {}
function AHAdvisor_BuyWhenFlush() buyWhenCache = {} end
function AHAdvisor_BuyWhen()
  local money = AHAdvisor_BuyMoney()
  local h0 = tonumber(date("%H")) or 0
  local key = table.concat({ h0, money, AHAdvisor_MinProfit(), AHAdvisor_MinRoi(), #((DB and DB.ledger) or {}) }, "/")
  local c = buyWhenCache
  if c.key == key and GetTime() - c.t < 30 then return c.cols, c.short end
  local cols, short = AHAdvisor_BuyWhenCalc(money, h0)
  buyWhenCache = { key = key, t = GetTime(), cols = cols, short = short }
  return cols, short
end

function AHAdvisor_BuyWhenCalc(money, h0)
  if money < 1 then return nil end
  local cand = AHAdvisor_BuyWhenCands()
  local slots = {}
  for k = 0, 23 do
    local hh = (h0 + k) % 24
    local spent, v, prof, names = AHAdvisor_BuyWhenSlot(hh, money, cand)
    if v > 0 then slots[#slots + 1] = { k = k, h = hh, v = v, prof = prof, spent = spent, names = names } end
  end
  if #slots == 0 then return nil end
  -- 4.12.: nejlepší hodina = nejvíc očekávaného zisku za tvoje peníze (dřív „nejvíc utracených“ – s velkým
  -- rozpočtem se utratilo všechno v každé hodině a rozhodovaly drobnosti)
  table.sort(slots, function(a, b)
    if math.abs(a.prof - b.prof) > 0.02 * math.max(a.prof, b.prof) then return a.prof > b.prof end
    if a.v ~= b.v then return a.v > b.v end
    return a.k < b.k
  end)
  local pick = {}
  for _, s in ipairs(slots) do
    local far = true
    for _, p in ipairs(pick) do if math.abs(p.k - s.k) < 3 then far = false end end
    if far then pick[#pick + 1] = s end
    if #pick == 2 then break end
  end
  table.sort(pick, function(a, b) return a.k < b.k end)
  -- pro tabulku pod Nákupem: každá hodina = sloupec, v něm hlavní itemy (podle zisku) a „% dní“, kdy byl
  -- item v tu hodinu pod nákupním limitem (1.12.: jeden dlouhý řádek se zalamoval a nebyl čitelný)
  local cols, short = {}, {}
  for _, s in ipairs(pick) do
    table.sort(s.names, function(a, b) return a.w > b.w end)
    local when = s.k == 0 and "teď" or string.format("%s%02d:00", (h0 + s.k >= 24) and "zítra " or "", s.h)
    local items = {}
    for i = 1, math.min(3, #s.names) do items[i] = { name = s.names[i].name, p = s.names[i].p, w = s.names[i].w } end
    cols[#cols + 1] = { when = when, items = items, more = math.max(0, #s.names - 3),
                        spent = s.spent, money = money, n = #s.names, prof = s.prof }
    short[#short + 1] = when .. " (zisk asi " .. coins(math.floor(s.prof)) .. ")"
  end
  return cols, "|cffffd200Kdy přijít nakoupit:|r " .. table.concat(short, " nebo ")
    .. " |cff888888(víc: klikni znovu na vybraný řádek – zavře detail)|r"
end

-- tabulka v dolní části (pod žlutou čarou, kde je jinak detail) – když není vybraný item
-- (1.12.: v místě řádků tabulky to vypadalo špatně):
--   Kdy přijít nakoupit  (vysvětlivka)
--   19:00                              22:00
--   Grilled Squid      levně 60 % dní  Grilled Squid      levně 75 % dní
--   …                                  …
--   a 11 dalších                       a 12 dalších
-- S vybraným itemem krátce v jeho detailu (state.buyWhenLine).
local buyWhenUI

-- zrušit výběr itemu v Nákupu (tlačítko „Zavřít detail“ / druhý klik na vybraný řádek): zavře detail
-- i graf, připravený nákup se zruší (nic se nekoupí)
function AHAdvisor_Deselect()
  if state.armed and state.armed.kind == "buy-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
  state.selected, state.clicked, state.armed, state.status, state.chart = nil, nil, nil, "", false
  AHAdvisor_Refresh()
end

function AHAdvisor_BuyWhenShow(buying)
  if not frame then return end
  local ui = buyWhenUI
  if not ui then
    ui = { box = CreateFrame("Frame", nil, frame), cols = {} }
    ui.box:SetSize(FRAME_W - 28, 120)
    ui.title = ui.box:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
    ui.title:SetPoint("TOPLEFT", 0, 0)
    ui.title:SetText(tx("Kdy přijít nakoupit"))
    ui.note = ui.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
    ui.note:SetPoint("LEFT", ui.title, "RIGHT", 12, 0)
    ui.note:SetTextColor(0.6, 0.6, 0.6)
    for c = 1, 2 do
      local x = (c - 1) * 530
      local col = {}
      col.when = ui.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightLarge")
      col.when:SetPoint("TOPLEFT", x, -26)
      -- 4.12.: šířka sloupce (při písmu 17 levý přetekl do pravého) – delší se zkrátí na „…“
      col.when:SetWidth(515)
      col.when:SetJustifyH("LEFT")
      col.when:SetWordWrap(false)
      -- každý item vlastní řádek (1.12.: víceřádkový text bez zalamování ukázal ve hře jen 1. řádek)
      col.names, col.pct = {}, {}
      for r = 1, 4 do
        local y = -52 - (r - 1) * 21
        local n = ui.box:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
        n:SetPoint("TOPLEFT", x + 12, y)
        n:SetWidth(330)
        n:SetJustifyH("LEFT")
        n:SetWordWrap(false)
        local p = ui.box:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
        p:SetPoint("TOPLEFT", x + 346, y)
        p:SetWidth(150)
        p:SetJustifyH("LEFT")
        p:SetWordWrap(false)
        col.names[r], col.pct[r] = n, p
      end
      ui.cols[c] = col
    end
    buyWhenUI = ui
    AHAdvisor_BuyWhenUI = ui   -- pro testy
  end
  local cols, short
  if buying then cols, short = AHAdvisor_BuyWhen() end
  -- volný detail = není vybraný item (detail pak má jen jeden řádek „Teď není nic ke koupi…“ / „Klikni na item“)
  local room = not (state.selected and item(state.selected))
  local dTop = 72 + HEAD_H + 8 + MAX_ROWS_UI * ROW_H
  ui.box:ClearAllPoints()
  -- nad ním je hláška detailu (2 řádky při velkém písmu) -> o kus níž, čím větší písmo
  ui.box:SetPoint("TOPLEFT", 14, -(dTop + 40 + math.max(0, (FH.fontSmall or 13) - 13) * 4))
  ui.box:SetShown((cols and room) and true or false)
  state.buyWhenLine = (cols and not room) and short or nil
  -- 4.12.: s čím se počítá (jen jisté peníze): máš + v poště + prodáno (přijde)
  if cols then
    local total, have, mail, sold = AHAdvisor_BuyMoney()
    local parts = { "máš " .. coins(have) }
    if mail > 0 then parts[#parts + 1] = "v poště " .. coins(mail) end
    if sold > 0 then parts[#parts + 1] = "prodáno, přijde " .. coins(sold) end
    ui.note:SetText(tx("|cffcccccc" .. table.concat(parts, " + ") .. (#parts > 1 and (" = |r|cffffffff" .. coins(total)) or "")
      .. "|r"))
  end
  local days = DATA.historyDays or 3
  for c = 1, 2 do
    local col, d = ui.cols[c], cols and cols[c]
    local names, pct = {}, {}
    if d then
      for _, it in ipairs(d.items) do
        names[#names + 1] = it.name
        -- „2 ze 3 dnů“ místo „67 %“: ať je vidět, na kolika dnech to stojí
        pct[#pct + 1] = string.format("|cffffffff%s|r |cff888888(levné %d z %d dnů)|r", coins(it.w or 0),
          math.floor(it.p * days / 100 + 0.5), days)
      end
      if d.more > 0 then names[#names + 1] = string.format("|cff888888a %d dalších|r", d.more); pct[#pct + 1] = "" end
      col.when:SetText(tx(string.format("|cffffffff%s|r  |cffcccccc– zisk asi|r |cff40ff40%s|r |cffcccccc(nakoupíš za %s, %d %s)|r",
        d.when, coins(math.floor(d.prof or 0)), coins(d.spent or 0), d.n or 0,
        (d.n == 1 and "item") or ((d.n or 0) <= 4 and (d.n or 0) > 1 and "itemy") or "itemů")))
    end
    col.when:SetShown(d ~= nil)
    for r = 1, 4 do
      col.names[r]:SetText(tx(names[r] or "")); col.names[r]:SetShown(names[r] ~= nil)
      col.pct[r]:SetText(tx(pct[r] or "")); col.pct[r]:SetShown(pct[r] ~= nil)
    end
  end
end

-- Nákup: hlavička a posouvání (samostatně kvůli limitu 60 upvalues v Lua 5.1)
local function buyChrome(buying)
  for _, hb in ipairs(headerButtons) do hb:SetShown(buying) end
  scrollUp:SetShown(buying); scrollDown:SetShown(buying); pageText:SetShown(buying)
  if buying then
    local vis, total = itemList()   -- napřed seznam: spočítá state.hiddenN pro tlačítko
    AHAdvisor_TopBtnText(buying)
    pageText:SetText(total > 0 and string.format("%d-%d/%d", state.scroll + 1, state.scroll + #vis, total) or "")
    scrollUp:SetEnabled(state.scroll > 0)
    scrollDown:SetEnabled(state.scroll + #vis < total)
    AHAdvisor_BuyWhenShow(true)
  else
    AHAdvisor_TopBtnText(buying)    -- mimo Nákup tlačítko schovat
    AHAdvisor_BuyWhenShow(false)
  end
end

-- ===== graf vývoje ceny v detailu (tlačítko „Graf ceny“) =====
-- sloupce = nejnižší cena na aukci po hodinách za poslední 3 dny (z PC: it.hist, konec DATA.histEnd),
-- čáry = max. nákup (zelená), cílová prodejní cena (zlatá), tvoje nákupní cena (modrá), trh teď (bílá)
local chart = { bars = {}, days = {}, refs = {} }
local CHART_X, CHART_W, CHART_H = 110, 940, 128

-- „kam by sahala tvoje aukce“ promítnutá do minulých dnů: vystavíš teď na dur hodin -> stejný úsek
-- před k = 1..3 dny. Graf má n hodinových sloupců, poslední začíná v endT. Vrací seznam
-- { k, x1, x2 (0..1 šířky grafu, oříznuté), lo, avg (nejnižší / průměrná cena sloupců v úseku),
--   hours (sloupců s cenou v úseku), cheap (z nich hodin, kdy byl trh aspoň na tvé ceně price = byl bys
--   nejlevnější), from/to (indexy sloupců) }.
function AHAdvisor_ChartWindows(hist, endT, dur, now, price)
  local n = #hist
  local out = {}
  if n == 0 or not endT or endT <= 0 or not dur then return out end
  local t0 = endT - (n - 1) * 3600            -- začátek prvního sloupce
  local span = n * 3600
  for k = 1, 3 do
    local s = now - k * 86400
    local e = s + dur * 3600
    if e > t0 and s < t0 + span then
      local lo, sum, cnt, cheap, from, to = nil, 0, 0, 0, nil, nil
      for i = 1, n do
        local hs = t0 + (i - 1) * 3600
        local v = hist[i]
        local mid = hs + 1800   -- sloupec patří do úseku, když v něm je jeho střed (24h = 24 sloupců)
        if mid >= s and mid < e then
          from, to = from or i, i
          if v and v > 0 then
            lo = (not lo or v < lo) and v or lo
            sum, cnt = sum + v, cnt + 1
            if price and v >= price then cheap = cheap + 1 end
          end
        end
      end
      out[#out + 1] = { k = k, x1 = math.max(0, (s - t0) / span), x2 = math.min(1, (e - t0) / span),
                        lo = lo, avg = cnt > 0 and math.floor(sum / cnt + 0.5) or nil,
                        hours = cnt, cheap = cheap, from = from, to = to }
    end
  end
  return out
end

-- „Dráž“ (2.12., přání uživatele u nasbíraných kůží: trh odpoledne vyskakoval na 2–8s, cíl 1s08): nejvyšší
-- cena, kterou nejnižší nabídka během okna aukce (stejná délka, stejná denní doba) držela aspoň 2 HODINY
-- ve 2 ze 3 posledních dnů (jednohodinové výkyvy se nepočítají – „aby se to prodalo“). Pro každý den
-- druhá nejvyšší hodina okna, z dnů druhá nejvyšší. Mínus 1c. nil = málo historie.
function AHAdvisor_HighPrice(id, dur)
  local it = item(id)
  if not (it and it.hist) then return nil end
  local h = it.hist
  local w = AHAdvisor_ChartWindows(h, DATA.histEnd, dur or sellDuration(it), time())
  local levels = {}
  for _, x in ipairs(w) do
    if x.hours > 0 and x.from then
      local vals = {}
      for i = x.from, x.to do if (h[i] or 0) > 0 then vals[#vals + 1] = h[i] end end
      if #vals >= 2 then
        table.sort(vals, function(a, b) return a > b end)
        levels[#levels + 1] = vals[2]
      end
    end
  end
  if #levels < 2 then return nil end
  table.sort(levels, function(a, b) return a > b end)
  return levels[2] - 1
end

-- cena „Dráž“ jako u koupených věcí (2.12., přání uživatele): současná nejnižší cena na trhu = „nákupní“;
-- kandidáti od nejvyšší: cena ze špiček (AHAdvisor_HighPrice), trh + 10 % zisku po poplatku (jako
-- min. marže nákupu), trh + poplatek (dostaneš aspoň dnešní cenu). Vezme se nejvyšší, za kterou by se
-- v posledních dnech prodalo aspoň 2 ze 3 dní (AHAdvisor_SellChance). Vrací cena, důvod; nil = žádná.
local DRAZ_MARGIN = 0.10
function AHAdvisor_DrazPrice(id, dur)
  local it = item(id)
  if not it then return nil end
  dur = dur or sellDuration(it)
  local cut = DATA.cut or 0.05
  local m = state.market[id]
  local low = m and m.min
  local cands = {}
  local hp = AHAdvisor_HighPrice(id, dur)
  if hp then cands[#cands + 1] = { hp, "trh ji v posledních dnech v tuhle dobu držel aspoň 2 h" } end
  if low and low > 0 then
    cands[#cands + 1] = { math.ceil(low * (1 + DRAZ_MARGIN) / (1 - cut)), "trh teď + 10 % zisku po poplatku" }
    cands[#cands + 1] = { math.ceil(low / (1 - cut)), "trh teď + poplatek (dostaneš aspoň dnešní cenu)" }
  end
  table.sort(cands, function(a, b) return a[1] > b[1] end)
  for _, c in ipairs(cands) do
    local s, d = AHAdvisor_SellChance(id, c[1], dur)
    if s and s >= 2 then return c[1], c[2], s, d end
  end
  return nil
end

-- od posledního prodeje itemu aukce vypršela nebo byla zrušena -> automatická Dráž se už nepoužije
local function failedSinceSale(id)
  local lastSale, failed = "", {}
  for _, e in ipairs(DB.ledger or {}) do
    if e.itemID == id then
      if e.kind == "sale" and (e.t or "") > lastSale then lastSale = e.t or "" end
      if e.kind == "expired" or e.kind == "cancel" then failed[#failed + 1] = e.t or "" end
    end
  end
  for _, t in ipairs(failed) do if t > lastSale then return true end end
  return false
end

-- je pro item zapnutá „Dráž“? Ruční volba (klik na cenu, state.sellHigh) má přednost; jinak podle
-- Nastavení -> Cena prodeje (DB.sellMode, 3.12.):
--   auto   = u nasbíraných (v deníku není nákup), když jde Dráž a nic od posledního prodeje nepropadlo
--   high   = všude, kde Dráž jde (i koupené), kromě itemů, kterým od posledního prodeje aukce propadla
--   normal = nikde (jen ruční klik na cenu)
function AHAdvisor_HighOn(id)
  local s = state.sellHigh and state.sellHigh[id]
  if s ~= nil then return s end
  local mode = DB and DB.sellMode or "auto"
  if mode == "normal" or failedSinceSale(id) then return false end
  if mode ~= "high" and lastBuyPrice(id) then return false end
  return AHAdvisor_DrazPrice(id) ~= nil
end

-- Nastavení -> Cena prodeje: Automaticky -> Vždy dráž -> Vždy normální; ruční volby (klik na cenu) se zahodí,
-- ať nové nastavení platí všude hned
AHAdvisor_SELL_MODES = { "auto", "high", "normal" }
AHAdvisor_SELL_MODE_NAME = { auto = "automaticky", high = "vždy dráž", normal = "vždy normální" }
function AHAdvisor_CycleSellMode()
  local cur, list = DB.sellMode or "auto", AHAdvisor_SELL_MODES
  for i, v in ipairs(list) do
    if v == cur then DB.sellMode = list[i % #list + 1] break end
  end
  if DB.sellMode == "auto" then DB.sellMode = nil end
  state.sellHigh = nil
  if state.armed and state.armed.kind == "sell" then state.armed = nil end   -- připravená cena by byla stará
end

-- klik na cenu v řádku Prodeje: Normální <-> Dráž (state.sellHigh, do zavření aukce)
function AHAdvisor_CyclePriceMode(id)
  id = id or state.selected
  local it = id and item(id)
  if not it then return end
  state.sellHigh = state.sellHigh or {}
  state.selected = id
  if state.armed and state.armed.kind == "sell" and state.armed.itemID == id then state.armed = nil end
  if AHAdvisor_HighOn(id) then
    state.sellHigh[id] = false          -- ruční volba přebije i automatickou Dráž u nasbíraných
    state.status = it.name .. ": cena normální (podle fronty a obvyklé ceny)."
  else
    local hp, why = AHAdvisor_DrazPrice(id, sellDuration(it))
    local normal = plannedSellPrice(id)
    if not hp then
      state.status = it.name .. ": Dráž nejde – vyšší cena by se podle dat neprodala (nebo chybí historie cen)."
    elseif hp <= normal then
      -- 2.12.: normální cena už je vyšší (úroveň z minulých dnů / nákupní cena) -> přepnutí by nic nezměnilo
      state.status = string.format("%s: normální cena %s je už vyšší než Dráž (%s) – dráž se podle dat neprodávalo.",
        it.name, money(normal), money(hp))
    else
      state.sellHigh[id] = true
      state.status = string.format("%s: cena Dráž %s – %s.", it.name, money(hp), why)
    end
  end
  AHAdvisor_Refresh()
end

-- šance prodeje (jen zobrazení, cenu nemění): kdyby se aukce téhle délky vystavila za tuhle cenu ve stejný
-- čas před 1–3 dny, ve kolika dnech by aspoň hodinu byla nejlevnější na aukci (= dostala by se na řadu).
-- Vrací prodalo-by-se dní, dní s daty; nil = bez historie (30.11.: 8h za 44s skoro jistě neprodá).
function AHAdvisor_SellChance(id, price, dur)
  local it = item(id)
  if not (it and it.hist and price) then return nil end
  local w = AHAdvisor_ChartWindows(it.hist, DATA.histEnd, dur or sellDuration(it), time(), price)
  local sold, days = 0, 0
  for _, x in ipairs(w) do
    if x.hours > 0 then
      days = days + 1
      if x.cheap > 0 then sold = sold + 1 end
    end
  end
  if days == 0 then return nil end
  return sold, days
end

function AHAdvisor_ChanceColor(sold, days)
  if sold == 0 then return "|cffff4040" end
  return sold * 2 >= days and "|cff40ff40" or "|cffffd200"
end

-- id = nil -> schovat vše (i tlačítko); jinak tlačítko ukázat a graf kreslit, když je zapnutý (state.chart)
function AHAdvisor_DrawChart(id)
  if not chart.box then return end
  -- Profese (3.12.): graf výrobku / materiálu receptu; item bez plánu má jen řadu cen (DATA.ph)
  local prof = state.tab == "prof"
  local it = id and (item(id) or (prof and AHAdvisor_PhItem(id)) or nil)
  -- Moje aukce: graf vybrané aukce je vždy zapnutý, tlačítko vrací na souhrn
  local own = state.tab == "own" and state.ownSel ~= nil and state.ownSel.id == id
  -- Moje aukce: zpět na souhrn = „< Zpět“ nahoře; tlačítko grafu dole jen v Nákupu / Prodeji / Profesi
  chart.btn:SetShown(it ~= nil and state.tab ~= "own")
  chart.btn:SetText(tx(prof and AHAdvisor_ProfChartLabel()
    or (own and "Zpět na souhrn" or (state.chart and "Zpět na detail" or "Graf ceny"))))
  if AHAdvisor_ActionLayout then AHAdvisor_ActionLayout() end
  local on = it and ((prof and state.profChart) or (not prof and (state.chart or own)))
  chart.box:SetShown(on and true or false)
  if not on then return end
  local h = it.hist or {}
  local vals = {}
  for _, v in ipairs(h) do if v > 0 then vals[#vals + 1] = v end end
  for _, b in ipairs(chart.bars) do b:Hide() end
  for _, d in ipairs(chart.days) do d:Hide() end
  for _, r in pairs(chart.refs) do r.line:Hide(); r.label:Hide() end
  for _, w in ipairs(chart.win or {}) do w.band:Hide(); w.edge:Hide() end
  if chart.winLabel then chart.winLabel:Hide() end
  if chart.winEnd then chart.winEnd:Hide() end
  if #vals == 0 then
    chart.title:SetText(tx("Pro tenhle item PC nemá historii cen."))
    chart.yTop:SetText(""); chart.yMid:SetText("")
    return
  end
  table.sort(vals)
  local m = state.market[id]
  -- cíl a cena vystavení podle zvolené délky aukce (tlačítko 2h/8h/24h překreslí graf)
  local dur = sellDuration(it)
  local selling = state.tab == "sell"
  -- vlastní aukce: tvoje cena = cena aukce, doba = kolik jí zbývá (úsek v minulých dnech do jejího konce)
  local ownEnd = own and state.ownSel.endsAt
  if own then dur = ownEnd and math.max(0, (ownEnd - time()) / 3600) or nil end
  -- Profese: bez nákupního limitu / cíle prodeje; u výrobku čára „materiál/ks“ (kolik stojí ho vyrobit)
  local refs = {
    buy = not (selling or own or prof) and it.buyLimit or nil,
    sell = not (own or prof) and targetFor(it, dur) or nil,
    list = (prof and state.profChartCost) or (own and state.ownSel.unit) or (selling and plannedSellPrice(id)) or nil,
    bought = lastBuyPrice(id),
    now = m and m.min or nil,
  }
  if refs.list and refs.list == refs.sell then refs.list = nil end   -- stejná cena = jedna čára
  -- měřítko bez extrémních špiček (když někdo vykoupí trh, cena vyskočí na nesmysl): strop
  -- = 1.5× 90. percentil, ale tak, aby byly vidět všechny čáry; vyšší sloupce jsou oranžové
  local top = math.min(vals[#vals], vals[math.max(1, math.ceil(#vals * 0.9))] * 1.5)
  for _, v in pairs(refs) do if v and v > 0 then top = math.max(top, v) end end
  top = top * 1.08
  local n = #h
  local bw = CHART_W / n
  local endT = DATA.histEnd or 0
  -- doba tvé aukce promítnutá do minulých dnů; sloupce v ní: zelené = trh byl aspoň na tvé ceně
  -- (byl bys nejlevnější, prodával by ses), červené = někdo byl levnější (podstřelil by tě)
  local myPrice = refs.list or refs.sell
  local wins = (chart.win and time and dur and not prof) and AHAdvisor_ChartWindows(h, endT, dur, time(), myPrice) or {}
  local inWin = {}
  for _, w in ipairs(wins) do
    for i = (w.from or 1), (w.to or 0) do inWin[i] = true end
  end
  for i, v in ipairs(h) do
    local b = chart.bars[i]
    if b and v > 0 then
      local hgt = math.max(1, math.min(v, top) / top * CHART_H)
      b:ClearAllPoints()
      b:SetPoint("BOTTOMLEFT", chart.box, "BOTTOMLEFT", (i - 1) * bw, 0)
      b:SetSize(math.max(1, bw - 1), hgt)
      if inWin[i] and myPrice then
        if v >= myPrice then b:SetColorTexture(0.2, 0.9, 0.3, 0.95) else b:SetColorTexture(1, 0.25, 0.25, 0.95) end
      elseif myPrice and #wins > 0 then
        -- mimo dobu aukce ztlumeně, ať vyniknou zelené/červené sloupce
        b:SetColorTexture(0.45, 0.55, 0.7, v > top and 0.5 or 0.3)
      elseif v > top then b:SetColorTexture(1, 0.5, 0.1, 0.9) else b:SetColorTexture(0.45, 0.6, 0.85, 0.75) end
      b:Show()
    end
  end
  local names = { buy = "max nákup", sell = "cíl " .. (dur or "") .. "h",
                  list = prof and "materiál/ks" or (own and "tvoje cena" or "vystavíš za"),
                  bought = "koupeno za", now = "trh teď" }
  for key, v in pairs(refs) do
    local r = chart.refs[key]
    if r and v and v > 0 then
      local y = v / top * CHART_H
      r.line:ClearAllPoints()
      r.line:SetPoint("BOTTOMLEFT", chart.box, "BOTTOMLEFT", 0, y)
      r.line:SetSize(CHART_W, 1)
      r.line:Show()
      r.label:ClearAllPoints()
      r.label:SetPoint("BOTTOMRIGHT", chart.box, "BOTTOMLEFT", CHART_W - (r.dx or 0), y + 1)
      r.label:SetText(tx(names[key] .. " " .. coins(v)))
      r.label:Show()
    end
  end
  chart.yTop:SetText(coins(math.floor(top)))
  chart.yMid:SetText(coins(math.floor(top / 2)))
  -- popisky hodin pod grafem (každé 3 h, u víc dnů každých 6 h; o půlnoci datum)
  local k = 0
  local step = (n > 36) and 6 or 3
  if endT > 0 and date then
    for i = 1, n do
      local t = endT - (n - i) * 3600
      local hh = tonumber(date("%H", t)) or 1
      if hh % step == 0 and chart.days[k + 1] then
        k = k + 1
        local d = chart.days[k]
        d:ClearAllPoints()
        d:SetPoint("TOP", chart.box, "BOTTOMLEFT", (i - 0.5) * bw, -2)
        d:SetText(hh == 0 and date("%d.%m.", t) or (hh .. "h"))
        d:Show()
      end
    end
  end
  -- kam by sahala tvoje aukce (zvolená délka), kdybys ji vystavil ve stejný čas před 1–3 dny (wins výš)
  for i, w in ipairs(wins) do
    local g = chart.win[i]
    local x1, x2 = w.x1 * CHART_W, w.x2 * CHART_W
    g.band:ClearAllPoints()
    g.band:SetPoint("BOTTOMLEFT", chart.box, "BOTTOMLEFT", x1, 0)
    g.band:SetSize(math.max(1, x2 - x1), CHART_H)
    -- u 24h aukce úseky navazují: nejvýraznější před 1 dnem, starší slaběji
    g.band:SetColorTexture(0.3, 1, 0.9, ({ 0.10, 0.06, 0.04 })[w.k] or 0.04)
    g.band:Show()
    if w.x1 > 0 then   -- začátek úseku (= „teď“ před k dny) je v grafu
      g.edge:ClearAllPoints()
      g.edge:SetPoint("BOTTOMLEFT", chart.box, "BOTTOMLEFT", x1, 0)
      g.edge:SetSize(1, CHART_H)
      g.edge:Show()
    end
  end
  local w1 = wins[1]
  if w1 and chart.winLabel then
    -- konec aukce: 2 px čára na konci nejnovějšího úseku (když je v grafu)
    if w1.x2 < 1 and chart.winEnd then
      chart.winEnd:ClearAllPoints()
      chart.winEnd:SetPoint("BOTTOMLEFT", chart.box, "BOTTOMLEFT", w1.x2 * CHART_W - 1, 0)
      chart.winEnd:SetSize(2, CHART_H)
      chart.winEnd:Show()
    end
    -- popisek nad grafem v jednom řádku (uvnitř grafu překrýval sloupce): kolik hodin z doby aukce
    -- bys byl nejlevnější (trh aspoň na tvé ceně), po dnech
    local dayName = { "včera", "předevčírem", "před 3 dny" }
    local per = {}
    for _, w in ipairs(wins) do
      if myPrice and (w.hours or 0) > 0 then
        local col = (w.cheap * 2 >= w.hours) and "|cff40ff40" or "|cffff6060"
        per[#per + 1] = string.format("%s %s%d/%d h|r", dayName[w.k] or "", col, w.cheap, w.hours)
      end
    end
    local head = own and string.format("Tvoje aukce skončí v %s (zbývá %dh%02dm).", date("%H:%M", ownEnd),
        math.floor(dur), math.floor((dur % 1) * 60))
      or string.format("Aukce %dh skončí v %s.", dur, date("%H:%M", time() + dur * 3600))
    chart.winLabel:SetText(tx(head ..
      (#per > 0 and ("  Nejlevnější za " .. coins(myPrice) .. " bys byl: " .. table.concat(per, ",  ")) or "")))
    chart.winLabel:Show()
  end
  local lo, hi = vals[1], vals[#vals]
  local span = (n % 24 == 0 and n >= 48) and string.format("poslední %d dny", n / 24) or string.format("posledních %d h", n)
  chart.title:SetText(tx(string.format("%s – nejnižší cena na aukci po hodinách, %s  (min %s, max %s)",
    it.name, span, coins(lo), coins(hi))))
end

-- Prodej: posouvání řádků (šipky / kolečko), vrací posun (1.12.: s 8 řádky na stránku je potřeba)
function AHAdvisor_SellChrome(n)
  local off = math.max(0, math.min(state.sellScroll or 0, math.max(0, n - MAX_ROWS_UI)))
  state.sellScroll = off
  local show = n > MAX_ROWS_UI
  scrollUp:SetShown(show); scrollDown:SetShown(show); pageText:SetShown(show)
  if show then
    pageText:SetText(string.format("%d-%d/%d", off + 1, math.min(n, off + MAX_ROWS_UI), n))
    scrollUp:SetEnabled(off > 0)
    scrollDown:SetEnabled(off + MAX_ROWS_UI < n)
  end
  return off
end

-- Moje aukce: posouvání řádků (šipky / kolečko), vrací posun
local function ownChrome(groups)
  local off = math.max(0, math.min(state.ownScroll or 0, math.max(0, #groups - MAX_ROWS_UI)))
  state.ownScroll = off
  local show = #groups > MAX_ROWS_UI
  scrollUp:SetShown(show); scrollDown:SetShown(show); pageText:SetShown(show)
  if show then
    pageText:SetText(string.format("%d-%d/%d", off + 1, math.min(#groups, off + MAX_ROWS_UI), #groups))
    scrollUp:SetEnabled(off > 0)
    scrollDown:SetEnabled(off + MAX_ROWS_UI < #groups)
  end
  return off
end

function AHAdvisor_Refresh()
  if not frame then return end
  local h = hourNow()
  local sList = sellList()
  local selling = (state.tab == "sell")
  local owning = (state.tab == "own")
  local profing = (state.tab == "prof")
  local setting = (state.tab == "set")
  local buying = not selling and not owning and not profing and not setting
  if AHAdvisor_TabSet then
    AHAdvisor_TabSet:SetText(tx(setting and "|cffffffff> Nastavení|r" or "Nastavení"))
    if setting then AHAdvisor_TabSet:LockHighlight() else AHAdvisor_TabSet:UnlockHighlight() end
  end
  tabBuy:SetText(tx(buying and "|cffffffff> Nákup|r" or "Nákup"))
  if AHAdvisor_TabProf then
    AHAdvisor_TabProf:SetText(tx(profing and "|cffffffff> Profese|r" or "Profese"))
    if profing then AHAdvisor_TabProf:LockHighlight() else AHAdvisor_TabProf:UnlockHighlight() end
  end
  tabSell:SetText(tx(string.format(selling and "|cffffffff> Prodej (%d)|r" or "Prodej (%d)", #sList)))
  local nOwn = state.owned and #state.owned
  tabOwn:SetText(tx((owning and "|cffffffff> " or "") .. "Moje aukce" .. (nOwn and (" (" .. nOwn .. ")") or "") .. (owning and "|r" or "")))
  for t, active in pairs({ [tabBuy] = buying, [tabSell] = selling, [tabOwn] = owning }) do
    if active then t:LockHighlight() else t:UnlockHighlight() end
  end
  if AHAdvisor_BackBtnUpdate then AHAdvisor_BackBtnUpdate() end
  -- detail na původní místo (velké písmo jen u vybraného itemu v Nákupu / Prodeji, níž)
  if AHAdvisor_DetailLayout then AHAdvisor_DetailLayout(nil) end
  if AHAdvisor_MoreBtn then
    local sel = (state.tab == "buy" or state.tab == "sell") and state.selected and item(state.selected)
    AHAdvisor_MoreBtn:SetShown(sel and not state.chart and true or false)
    AHAdvisor_MoreBtn:SetText(tx(state.detailMore and "Méně" or "Víc"))
  end
  title:SetText(tx(string.format("AH Advisor  %s   |cffffffffpeníze %s|r |cff888888(rezerva %s)|r   dnes utraceno %s",
    date("%H:%M"), coins(GetMoney()), coins(AHAdvisor_Reserve()), coins(spentToday()))))
  -- v „Moje aukce“ se nic nekupuje ani nevystavuje: dole jen Obnovit
  bAction:SetShown(not owning and not setting)
  bNext:SetShown(not owning and not profing and not setting)
  buyChrome(buying)
  for _, fs in ipairs(sellHeader) do fs:SetShown(selling) end
  for _, fs in ipairs(ownHeader) do fs:SetShown(owning) end
  for _, box in ipairs(ownBoxes) do box:SetShown(owning) end
  if ownNote then ownNote:SetShown(owning) end
  if AHAdvisor_CheckFS and not owning then AHAdvisor_CheckFS:Hide() end   -- jen v Moje aukce
  if ownSumRow and not owning then ownSumRow:Hide() end
  -- Profese: vlastní tabulka receptů (konec souboru), ostatní tabulky schovat
  if AHAdvisor_ProfShow then AHAdvisor_ProfShow(profing) end
  if AHAdvisor_SetShow then AHAdvisor_SetShow(setting) end
  if setting then
    for i = 1, MAX_ROWS_UI do rowButtons[i]:Hide(); sellRows[i]:Hide(); ownRows[i]:Hide() end
    detailIcon:Hide()
    AHAdvisor_DrawChart(nil)
    AHAdvisor_SetRefresh()
    return
  end
  if profing then
    for i = 1, MAX_ROWS_UI do rowButtons[i]:Hide(); sellRows[i]:Hide(); ownRows[i]:Hide() end
    detailIcon:Hide()
    AHAdvisor_DrawChart(nil)
    AHAdvisor_ProfRefresh()
    return
  end
  local groups = owning and groupOwned() or {}
  local off = owning and ownChrome(groups) or 0
  for i = 1, MAX_ROWS_UI do
    local b = ownRows[i]
    local info = groups[off + i]
    if info then
      fillOwnRow(b, info)
      b:Show()
    else
      b:Hide()
    end
  end
  if owning then
    for i = 1, MAX_ROWS_UI do rowButtons[i]:Hide(); sellRows[i]:Hide() end
    detailIcon:Hide()
    local head = (state.owned == nil) and "Načítám tvoje aukce…"
      or (#state.owned == 0 and "Nemáš žádné vystavené aukce.")
      or ""
    detail:SetText("")
    fillOwnBoxes(head)
    -- vybraný řádek -> graf místo souhrnných boxů
    local s = state.ownSel
    if s and not item(s.id) then state.ownSel, s = nil, nil end
    for _, box in ipairs(ownBoxes) do box:SetShown(s == nil) end
    if ownNote then ownNote:SetShown(s == nil) end
    if s and ownSumRow then ownSumRow:Hide() end   -- řádek Součet je tam, kde má graf nadpis
    AHAdvisor_DrawChart(s and s.id or nil)
    return
  end
  local sOff = selling and AHAdvisor_SellChrome(#sList) or 0
  for i = 1, MAX_ROWS_UI do
    local b = sellRows[i]
    local id = selling and sList[sOff + i]
    if id then
      fillSellRow(b, id)
      b:Show()
    else
      b:Hide()
    end
  end
  if selling then
    for i = 1, MAX_ROWS_UI do rowButtons[i]:Hide() end
    if #sList == 0 then
      detailIcon:Hide()
      detail:SetText(tx("Nic k prodeji – v bagu nemáš žádný item, ke kterému PC zná ceny. Kupuj v záložce Nákup."
        .. (AHAdvisor_SellHiddenLine() and ("\n" .. AHAdvisor_SellHiddenLine()) or "")))
      AHAdvisor_DrawChart(nil)
      return
    end
  end

  local sKey, sAsc = sortSpec()
  for _, hb in ipairs(headerButtons) do
    local active = (hb.col.sort == sKey)
    hb.fs:SetText(tx(active and ("|cffffffff" .. hb.col.label .. (sAsc and " ^" or " v") .. "|r") or hb.col.label))
  end

  local list = itemList()
  for i = 1, MAX_ROWS_UI do
    local b = rowButtons[i]
    local id = (not selling) and list[i]
    if id then
      fillRow(b, id, h)
      AHAdvisor_RowSep(b, list, i)
      b:Show()
    else
      b:Hide()
    end
  end

  AHAdvisor_SetBtnText(bAction, tx(mainActionLabel()))
  if AHAdvisor_ActionLayout then AHAdvisor_ActionLayout() end

  local id = state.selected
  if not id or not item(id) then
    detailIcon:Hide()
    detail:SetText(tx(#list == 0 and ((state.hiddenN or 0) > 0
        and ("Teď není nic ke koupi (nic pod limitem se ziskem). Klikni Obnovit ceny. Schováno " .. (state.hiddenN or 0)
          .. " itemů – všechny ukážeš v záložce Nastavení (Jen koupitelné).")
        or "Žádný plán. Na PC: python3 advise.py --export, pak /reload")
      or "Klikni na item v tabulce."))
    AHAdvisor_DrawChart(nil)
    return
  end
  local it = item(id)
  detailIcon:SetTexture(itemIcon(id))
  detailIcon:Show()
  local lines = {}
  local count = bagScan(id)
  local pct = function(x) return math.floor((x or 0) * 100 + 0.5) end
  lines[#lines + 1] = string.format("%s%s|r   %s", qualityColor(id), it.name,
    inPlan(id) and string.format("|cff00ff00v plánu – na tvoje peníze %d ks|r%s", currentPlan()[id],
        it.bonus and "  |cff66ccff(+jistota: minule se ti prodal se ziskem)|r" or "")
      or (it.blocked and ("|cffff6060mimo nákup – " .. it.blocked .. "|r"))
      or (alreadyHave(id) and "|cff888888mimo plán – už ho máš na aukci / v bagu, další nekupuj, dokud se neprodá|r")
      or "|cff888888mimo plán (na tvoje peníze se nevejde nebo je slabší)|r")
  if it.slow then
    lines[#lines + 1] = "|cffd080ffPomalé:|r před tebou je dlouhá fronta, může se prodávat hůř (počítej až se 2 dny / "
      .. "druhým vystavením). Záloha je jen pár copperů, tak neprodané klidně vystav znovu; kupuje se polovina kusů."
  end

  if selling then
    local dur = sellDuration(it)
    local bought = lastBuyPrice(id)
    local made = not bought and AHAdvisor_MadeCost(id)
    local m = state.market[id]
    lines[#lines + 1] = string.format("|cffffd200V bagu:|r %d ks%s", count,
      bought and ("  ·  koupeno za " .. coins(bought) .. "/ks")
        or (made and ("  ·  vyrobeno za " .. coins(made) .. "/ks (materiál)")) or "")
    local price = plannedSellPrice(id)
    lines[#lines + 1] = string.format("|cffffd200Vystavit:|r na %dh za %s/ks  ·  trh teď %s  ·  cíl %s%s",
      dur, coins(price), m and (m.min and coins(m.min) or "nic") or "?", coins(targetFor(it, dur)),
      (it.sellFloor or 0) > 0 and ("  ·  nejméně " .. coins(it.sellFloor)) or "")
    do   -- 4.12.: obchodník vs. aukce
      local s1, d1 = AHAdvisor_SellChance(id, price, dur)
      local better, vu, net = AHAdvisor_VendorBetter(id, price,
        AHAdvisor_Deposit(id, dur, math.max(1, count)) / math.max(1, count), s1, d1)
      if better then
        lines[#lines + 1] = string.format("|cffff9933Výhodnější u obchodníka:|r %s/ks hned (aukce čistě ~%s/ks po poplatku a riziku zálohy) – vystavit jde i tak",
          coins(vu), coins(math.max(0, math.floor(net))))
      end
    end
    local nClear = AHAdvisor_Clearance(id)
    if nClear then
      local be = breakEven(id)
      local low = m and m.min
      lines[#lines + 1] = string.format("|cffff9933VÝPRODEJ:|r od posledního prodeje %d× vystaveno a neprodalo se – cena 1c pod nejlevnější, nejníž za nákupní cenu%s",
        nClear, be and (" (" .. coins(be) .. ")") or "")
      if be and low and low - 1 < be then
        lines[#lines + 1] = string.format("|cffff6060Trh (%s) je pod tvou nákupní cenou – za %s se nejspíš neprodá. Počkej, nebo prodej se ztrátou ručně.|r",
          coins(low), coins(be))
      end
    end
    -- proč tahle cena: fronta před tebou vs. kolik se stihne prodat za dobu aukce
    local r = state.results[id]
    local fresh = r and GetTime() - r.t <= 900
    if not fresh then
      lines[#lines + 1] = "|cff888888Cena podle fronty: ? – klikni na řádek (zjistí, kolik kusů je na aukci levněji)|r"
    else
      local qp, ahead, cap = queuePrice(id, r.rows)
      local tgt = targetFor(it, dur)
      local atTarget = unitsAhead(id, tgt) or 0
      if price > qp then
        lines[#lines + 1] = AHAdvisor_SellWhy(id, dur, price, qp)
      elseif cap then
        lines[#lines + 1] = string.format("|cffffd200Před tebou:|r %s  ·  za %dh se stihne prodat ~%d ks (opatrný odhad)%s",
          (ahead or 0) == 0 and "|cff00ff00nikdo|r" or (ahead .. " ks"), dur, math.floor(cap + 0.5),
          price < tgt and string.format("  |cff888888(za cíl %s by před tebou bylo %d ks – nestihlo by se)|r", coins(tgt), atTarget) or "")
      else
        lines[#lines + 1] = string.format("|cffffd200Před tebou:|r %s",
          (ahead or atTarget) == 0 and "|cff00ff00nikdo|r" or ((ahead or atTarget) .. " ks"))
      end
    end
    -- záloha za vystavení všech kusů v bagu (platí se hned, vrátí se jen při prodeji)
    do
      local money0 = GetMoney()
      local fits = AHAdvisor_DepositFit(id, dur, count, money0)
      lines[#lines + 1] = string.format("|cffffd200Záloha za %d ks:|r 24h %s  ·  8h %s  ·  2h %s   |cff888888(máš %s%s)|r",
        count, coins(AHAdvisor_Deposit(id, 24, count)), coins(AHAdvisor_Deposit(id, 8, count)),
        coins(AHAdvisor_Deposit(id, 2, count)),
        coins(money0), fits < count and string.format(" – na %dh se vejde jen %d ks", dur, fits) or "")
    end
    if bought then
      local net = price * (1 - (DATA.cut or 0.05)) - bought   -- záloha se při prodeji vrátí
      if net < 0 then
        lines[#lines + 1] = string.format("|cffff6060Za tuhle cenu proděláš %s/ks|r (koupeno za %s) – buď prodej se ztrátou, nebo počkej, až se trh zvedne.",
          coins(-net), coins(bought))
      end
    end
    lines[#lines + 1] = "|cff888888Délku změníš tlačítkem v řádku (2h / 8h / 24h), cena se přepočítá.|r"
  else
    -- kdy přijít nakoupit: s vybraným itemem jen krátce (tabulka je v dolní části bez výběru, AHAdvisor_BuyWhenShow)
    if state.buyWhenLine then lines[#lines + 1] = state.buyWhenLine end
    -- KOUPIT: kdy, za kolik, a jestli teď
    local m = state.market[id]
    local verdict
    if m and m.min and m.approx then
      verdict = "|cffaaaaaaneověřeno – klikni na řádek (může to být aukce jen na přihoz)|r"
    elseif m and m.min then
      verdict = (m.min <= it.buyLimit) and "|cff00ff00kupuj|r" or "|cffff6060čekej|r"
      if m.min > it.buyLimit then
        local nh, np = AHAdvisor_NextCheap(it)
        verdict = verdict .. (nh and string.format(" |cff888888(obvykle levně kolem %d:00, %d %% dní)|r", nh, np)
          or " |cff888888(v posledních dnech pod limitem jen výjimečně)|r")
      end
    else
      verdict = "|cff888888klikni Obnovit ceny|r"
    end
    lines[#lines + 1] = string.format("|cffffd200Koupit:|r kdykoli do %s/ks  ·  cena teď %s  ->  %s",
      coins(it.buyLimit), m and (m.min and coins(m.min) or "nic") or "?", verdict)
    -- PRODAT: doporučená možnost
    local o = bestOption(it)
    local listWhen = (it.listHour == it.buyHour) and "hned vystavit" or string.format("v %02d:00 vystavit", it.listHour)
    lines[#lines + 1] = string.format("|cffffd200Prodat:|r %s na %dh za ~%s  ·  čistě %s/ks (marže +%d %%)  ·  vyšlo %d %% dní",
      listWhen, it.duration, coins(it.sellTarget), o and coins(o.net) or "?",
      math.floor(SORTS.roi[1](id, it) * 100 + 0.5), pct(it.hit))
    lines[#lines + 1] = string.format("|cffffd200Záloha:|r %s/ks  |cff888888(při prodeji se vrátí, propadne jen když se neprodá – v zisku není, Výnos s ní počítá)|r",
      coins(math.ceil(AHAdvisor_DepUnit(id))))
    local rn, rp, ru = AHAdvisor_RealNet(id)
    lines[#lines + 1] = rn and string.format("|cffffd200Když koupíš teď:|r za %s/ks a hned vystavíš za %s/ks (podle nabídek na aukci)  ->  %sčistě %s/ks|r",
        coins(ru), coins(rp), rn < 0 and "|cffff6060" or "|cff00ff00", coins(rn))
      or "|cff888888Skutečný zisk teď: klikni na řádek (zjistí nabídky na aukci) – zatím odhad z historie.|r"
    local ahead = aheadAfterBuy(id)
    lines[#lines + 1] = ahead == nil and "|cff888888Před tebou při prodeji: ? – klikni na řádek (zjistí nabídky na aukci)|r"
      or string.format("|cffffd200Před tebou při prodeji:|r %s  |cff888888(cizí kusy za %s a míň, prodají se dřív než tvoje)|r",
        ahead == 0 and "|cff00ff00nikdo – budeš nejlevnější|r" or (ahead .. " ks"), coins(it.sellTarget))
    -- KOLIK KOUPIT A ZISK (stejné číslo jako ve sloupci „Zisk celkem“)
    local pu = plannedUnits(id)
    local why = freshResults(id) and "kolik je teď na aukci pod limitem"
      or (inPlan(id) and "podle plánu na tvoje peníze" or "na kolik máš peníze")
    lines[#lines + 1] = string.format("|cffffd200Koupíš:|r %d ks  ->  |cffffffffočekávaný zisk %s|r (se šancí prodeje a zálohou)   |cff888888(%s; trh unese %d ks)|r",
      pu, coins(expectedTotal(it, id)), why, it.maxUnits or 0)
    lines[#lines + 1] = AHAdvisor_QtyWhy(id)
    -- CO UDĚLÁ KLIK NA KUP
    local want = wantUnits(id)
    local done = boughtToday(id)
    local eq, et, exact = buyEstimate(id, want)
    local doneTxt = done > 0 and string.format("  |cff888888(dnes už koupeno %d ks)|r", done) or ""
    local minP = AHAdvisor_MinProfit()
    if eq > 0 and expectedTotal(it, id) < minP then
      lines[#lines + 1] = string.format("|cffffd200Klik na KUP:|r teď ne – zisk celkem %s je pod tvým minimem %s (změníš v záložce Nastavení)",
        coins(expectedTotal(it, id)), coins(minP))
    elseif eq > 0 and not AHAdvisor_RoiOk(id) then
      lines[#lines + 1] = string.format("|cffffd200Klik na KUP:|r teď ne – výnos +%d %% je pod tvým minimem %d %% (změníš v záložce Nastavení)",
        math.floor(AHAdvisor_Roi(id) * 100 + 0.5), math.floor(AHAdvisor_MinRoi() * 100 + 0.5))
    elseif eq > 0 then
      lines[#lines + 1] = string.format("|cffffd200Klik na KUP:|r %s %d ks  ->  |cffffffffstrhne ti %s%s|r  (Ø %s/ks)%s",
        exact and "koupí" or "koupí asi", eq, exact and "" or "~", coins(et), coins(et / eq), doneTxt)
      lines[#lines + 1] = exact
        and "|cff888888Spočteno z aktuálních nabídek. 1. klik na KUP (nebo na řádek) ověří cenu, zelené KUP pak koupí.|r"
        or "|cff888888Odhad z nejnižší ceny – přesnou částku uvidíš po kliknutí na řádek.|r"
    else
      local cap = it.maxUnits or it.units or 0
      local why
      if want == 0 then
        why = (done >= cap) and string.format("dnes už máš denní maximum %d ks (víc trh za kolečko neunese)", cap)
          or "nemáš na to peníze"
      else
        -- jednotlivé aukce nejdou koupit napůl: levné balíky můžou být větší, než kolik smíš koupit
        local bigger = false
        local fr = freshResults(id)
        for _, x in ipairs((fr and fr.rows) or {}) do
          if not x.mine and x.unit <= it.buyLimit and (x.qty or 1) > want then bigger = true end
        end
        why = bigger and string.format("pod limitem jsou jen balíky větší než %d ks, které dnes ještě smíš koupit (denní max. %d)", want, cap)
          or ("pod limitem " .. coins(it.buyLimit) .. " nikdo neprodává")
      end
      lines[#lines + 1] = string.format("|cffffd200Klik na KUP:|r teď nic – %s%s", why, doneTxt)
    end
    -- jiné délky
    local alt = {}
    for _, x in ipairs(it.options or {}) do
      if not (x.listHour == it.listHour and x.duration == it.duration) then
        alt[#alt + 1] = string.format("%dh ~%s (%d %%)", x.duration, coins(x.sell), pct(x.hit))
      end
    end
    if #alt > 0 then lines[#lines + 1] = "|cff888888Jiné délky: " .. table.concat(alt, "  ·  ") .. "|r" end
    local onAH, ahPrice = onAuction(id)
    local bt = boughtToday(id)
    if onAH > 0 or count > 0 or bt > 0 then
      lines[#lines + 1] = string.format("|cff66ccffUž máš:|r %d ks na aukci%s  ·  %d v bagu%s  ·  dnes koupeno %d ks",
        onAH, ahPrice and (" za " .. coins(ahPrice)) or "", count, count > 0 and " (-> záložka Prodej)" or "", bt)
    end
  end
  lines[#lines + 1] = AHAdvisor_HistLine(id)   -- tvoje historie s itemem (i v celém detailu „Víc“)
  if state.status ~= "" then lines[#lines + 1] = "|cffffffff" .. state.status .. "|r" end
  if selling and AHAdvisor_SellHiddenLine() then lines[#lines + 1] = AHAdvisor_SellHiddenLine() end
  -- zapnutý graf ceny nahradí text detailu (tlačítko „Graf ceny“ / „Zpět na detail“)
  -- výchozí je zjednodušený detail (velké písmo + pár řádků), tlačítko „Víc“ ukáže všechno (1.12.)
  local big, small
  if state.detailMore then
    big = table.remove(lines, 1)
    small = lines
  else
    big, small = AHAdvisor_DetailSummary(id, selling)
  end
  AHAdvisor_DetailLayout(not state.chart and big or nil)
  detail:SetText(state.chart and "" or tx(table.concat(small, "\n")))
  AHAdvisor_DrawChart(id)
end

-- 4.12.: text tlačítka výšky 40: dva řádky velkým písmem lezou přes okraj -> s „\n“ normální písmo
-- (i když se dlouhý text zalomí sám: delší než šířka textu v tlačítku)
function AHAdvisor_SetBtnText(b, text)
  local two = type(text) == "string" and text:find("\n", 1, true)
  if not two then
    pcall(b.SetNormalFontObject, b, "FHFontNormalLarge")
    pcall(b.SetHighlightFontObject, b, "FHFontHighlightLarge")
    b:SetText(text)
    local fs = b.GetFontString and b:GetFontString()
    local sw = fs and fs.GetStringWidth and fs:GetStringWidth()
    local fw = fs and fs.GetWidth and fs:GetWidth()
    if type(sw) == "number" and type(fw) == "number" and fw > 0 and sw > fw then two = true end
  end
  if two then
    -- nejvýš 14 bodů: 2 řádky po 17 se do výšky 40 nevejdou ani normálním písmem (4.12. večer)
    pcall(b.SetNormalFontObject, b, "FHFontNormalMid")
    pcall(b.SetHighlightFontObject, b, "FHFontHighlightMid")
    b:SetText(text)
  end
end

local function makeButton(parent, label, w, onClick)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(w, 40)
  pcall(b.SetNormalFontObject, b, "FHFontNormalLarge")
  pcall(b.SetHighlightFontObject, b, "FHFontHighlightLarge")
  b:SetText(tx(label))
  b:SetScript("OnClick", onClick)
  return b
end

local function buildUI()
  if frame then return end
  local top = 72   -- titulek (0–26) + pruh záložek (28–64) + mezera
  local ok, f = pcall(CreateFrame, "Frame", "AHAdvisorFrame", UIParent, "BasicFrameTemplateWithInset")
  if ok and f then
    frame = f
  else
    frame = CreateFrame("Frame", "AHAdvisorFrame", UIParent)
    local bg = frame:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.07, 0.92)
  end
  frame:SetSize(FRAME_W, top + HEAD_H + 8 + MAX_ROWS_UI * ROW_H + 230)
  frame:SetFrameStrata("HIGH")
  frame:SetClampedToScreen(true)
  -- zavřený panel (X / zavření aukce) -> herní okno aukce zase vidět (AHAdvisor_BlizzAH)
  if frame.HookScript then
    frame:HookScript("OnHide", function() AHAdvisor_BlizzAH(false); AHAdvisor_CursorFocus(false) end)
  end
  -- přesouvání tažením za panel; pozice se uloží
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  -- přes celou obrazovku se netáhne (výchozí); v „Menší okno“ ano
  frame:SetScript("OnDragStart", function(self) if DB.fit == false then self:StartMoving() end end)
  frame:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if DB.fit ~= false then return end
    local point, _, relPoint, x, y = self:GetPoint()
    DB.pos = { point, relPoint, x, y }
  end)

  title = frame:CreateFontString(nil, "OVERLAY", "FHFontNormal")
  title:SetPoint("TOPLEFT", 36, -6)
  title:SetPoint("TOPRIGHT", -310, -6)
  if FH.ShotButton then FH.ShotButton(frame, 8, -2) end   -- snímek pro Clauda
  title:SetJustifyH("LEFT")
  -- celá obrazovka / menší okno: v záložce Nastavení (1.12.)

  -- ukazatel průběhu načítání (ceny po dávkách, pak přesné nabídky) vpravo v titulku;
  -- po dokončení krátce zeleně „Hotovo“. Jen zobrazuje, nic neposílá.
  local prog = CreateFrame("StatusBar", nil, frame)
  prog:SetSize(270, 16)
  prog:SetPoint("TOPRIGHT", -34, -5)
  prog:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
  prog:SetMinMaxValues(0, 1)
  local pbg = prog:CreateTexture(nil, "BACKGROUND")
  pbg:SetAllPoints()
  pbg:SetColorTexture(0, 0, 0, 0.5)
  local ptxt = prog:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  ptxt:SetPoint("CENTER")
  prog:Hide()
  local acc, wasBusy, doneUntil = 0, false, 0
  local ticker = CreateFrame("Frame", nil, frame)
  ticker:SetScript("OnUpdate", function(_, elapsed)
    acc = acc + (elapsed or 0)
    if acc < 0.15 then return end
    acc = 0
    local label, done, total = AHAdvisor_Progress()
    if label then
      wasBusy = true
      prog:SetStatusBarColor(1, 0.75, 0.1)
      prog:SetMinMaxValues(0, total)
      prog:SetValue(done)
      local wait = (state.tab == "buy" and (state.verifyN or 0) > 0)
        and string.format("  · %d nových ke koupi se ověřuje", state.verifyN) or ""
      ptxt:SetText(tx(string.format("%s  %d / %d%s", label, done, total, wait)))
      prog:Show()
    elseif wasBusy then
      wasBusy, doneUntil = false, GetTime() + 1.5
      prog:SetStatusBarColor(0.2, 0.8, 0.3)
      prog:SetMinMaxValues(0, 1)
      prog:SetValue(1)
      ptxt:SetText("Hotovo")
      prog:Show()
      AHAdvisor_Refresh()
    elseif GetTime() > doneUntil then
      prog:Hide()
    end
  end)

  -- hlavička tabulky
  -- hlavička: klik = seřadit podle sloupce, další klik = obrátit pořadí
  -- velká tlačítka (HEAD_H) s podkladem, ať je na Decku vidět, kam kliknout; sloupec „now“ nemá
  -- popisek – na jeho místě jsou šipky posouvání
  for _, col in ipairs(COLS) do
    if col.key == "now" then break end
    local hb = CreateFrame("Button", nil, frame)
    hb:SetPoint("TOPLEFT", 10 + col.x - 2, -top + 4)
    hb:SetSize(col.w + 2, HEAD_H)
    local hbg = hb:CreateTexture(nil, "BACKGROUND")
    hbg:SetAllPoints()
    hbg:SetColorTexture(1, 1, 1, 0.07)
    local hl = hb:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 0.82, 0, 0.25)
    local fs = hb:CreateFontString(nil, "OVERLAY", "FHFontNormal")
    fs:SetPoint("TOPLEFT", 4, 0)
    fs:SetPoint("BOTTOMRIGHT", -4, 0)
    fs:SetJustifyH(col.justify)
    hb.fs, hb.col = fs, col
    hb:SetScript("OnClick", function(self)
      local key, asc = sortSpec()
      if key == self.col.sort then
        DB.sortKey, DB.sortDesc = key, asc      -- obrátit
      else
        DB.sortKey, DB.sortDesc = self.col.sort, nil
      end
      AHAdvisor_FreezeBuyable()
      state.regroup = true
      state.scroll = 0
      AHAdvisor_Refresh()
      AHAdvisor_Prices()          -- ceny pro nově zobrazené řádky (jen čtení)
    end)
    headerButtons[#headerButtons + 1] = hb
  end

  -- posouvání tabulky Nákup: šipky v hlavičce (o stránku) a kolečko myši (o 3 řádky)
  local function scrollBy(n)
    if state.tab == "prof" then AHAdvisor_ProfScroll(n) return end
    if state.tab == "sell" then
      local before = state.sellScroll or 0
      local step = (math.abs(n) >= MAX_ROWS_UI) and n or ((n > 0) and 1 or -1)
      state.sellScroll = math.max(0, before + step)   -- horní mez hlídá AHAdvisor_SellChrome
      if state.sellScroll ~= before then AHAdvisor_Refresh() end
      return
    end
    if state.tab == "own" then
      local before = state.ownScroll or 0
      local step = (math.abs(n) >= MAX_ROWS_UI) and n or ((n > 0) and 1 or -1)
      state.ownScroll = math.max(0, before + step)   -- horní mez hlídá ownChrome
      if state.ownScroll ~= before then AHAdvisor_Refresh() end
      return
    end
    if state.tab ~= "buy" then return end
    local before = state.scroll
    state.scroll = (state.scroll or 0) + n
    local _, total = itemList()
    clampScroll(total)
    if state.scroll ~= before then
      AHAdvisor_Refresh()
      AHAdvisor_Prices()          -- ceny nově zobrazených řádků (jen čtení)
    end
  end
  local function smallButton(label, x, fn)
    local sb = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    sb:SetSize(40, HEAD_H)
    sb:SetPoint("TOPLEFT", 10 + x, -top + 4)
    sb:SetText(label)
    sb:SetFrameLevel(frame:GetFrameLevel() + 5)
    sb:SetScript("OnClick", fn)
    return sb
  end
  -- nad sloupcem s tlačítkem KUP (x 940–1070, bez popisku); 1.12.: po rozšíření okna zůstaly na 842/934
  -- a překrývaly hlavičky „Vyšlo“ a „Před tebou“
  scrollUp = smallButton("<", 942, function() scrollBy(-MAX_ROWS_UI) end)
  scrollDown = smallButton(">", 1030, function() scrollBy(MAX_ROWS_UI) end)
  pageText = frame:CreateFontString(nil, "OVERLAY", "FHFontNormalSmall")
  pageText:SetPoint("LEFT", scrollUp, "RIGHT", 0, 0)
  pageText:SetPoint("RIGHT", scrollDown, "LEFT", 0, 0)
  pageText:SetJustifyH("CENTER")
  frame:EnableMouseWheel(true)
  frame:SetScript("OnMouseWheel", function(_, delta) scrollBy(-delta * 3) end)

  for i = 1, MAX_ROWS_UI do
    local b = CreateFrame("Button", nil, frame)
    b:SetSize(FRAME_W - 20, ROW_H - 2)
    b:SetPoint("TOPLEFT", 10, -(top + HEAD_H + 2) - (i - 1) * ROW_H)
    if i % 2 == 0 then
      local stripe = b:CreateTexture(nil, "BACKGROUND")
      stripe:SetAllPoints()
      stripe:SetColorTexture(1, 1, 1, 0.04)
    end
    b.sel = b:CreateTexture(nil, "BORDER")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.22)
    b.sel:Hide()
    -- čára nad prvním řádkem „ostatních“ (pod koupitelnými)
    b.sep = b:CreateTexture(nil, "OVERLAY")
    b.sep:SetPoint("TOPLEFT", 0, 2)
    b.sep:SetPoint("TOPRIGHT", 0, 2)
    b.sep:SetHeight(2)
    b.sep:SetColorTexture(1, 0.82, 0, 0.8)
    b.sep:Hide()
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.10)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(ROW_H - 4, ROW_H - 4)
    b.icon:SetPoint("LEFT", 2, 0)
    b.cells = {}
    for _, col in ipairs(COLS) do
      local fs = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
      fs:SetPoint("LEFT", col.x, 0)
      fs:SetWidth(col.w)
      fs:SetJustifyH(col.justify)
      fs:SetWordWrap(false)
      b.cells[col.key] = fs
    end
    -- KUP přímo v řádku (1. klik ověří cenu, 2. klik koupí; klik na řádek cenu ověří taky – viz AHAdvisor_RowBuy)
    local nowCol = COLS[#COLS]
    b.buyBtn = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
    b.buyBtn:SetSize(nowCol.w, ROW_H - 2)
    b.buyBtn:SetPoint("LEFT", nowCol.x, 0)
    -- menší písmo, ať se vejdou 2 řádky: „KUP 37 ks“ a částka, kterou to strhne (Row = nejvýš 13, 4.12.)
    pcall(b.buyBtn.SetNormalFontObject, b.buyBtn, "FHFontNormalRow")
    pcall(b.buyBtn.SetHighlightFontObject, b.buyBtn, "FHFontHighlightRow")
    b.buyBtn:Hide()
    b.buyBtn:SetScript("OnClick", function(self)
      AHAdvisor_RowBuy(self:GetParent().itemID)
    end)
    b:SetScript("OnClick", function(self)
      -- klik na už vybraný řádek = zrušit výběr (dole se pak ukáže „Kdy přijít nakoupit“, 1.12.)
      if self.itemID and self.itemID == state.selected then AHAdvisor_Deselect() return end
      -- klik = vybrat item; když na něj nejsou čerstvé výsledky, zároveň jedno vyhledání
      selectItem(self.itemID)
      if state.open and not AHAdvisor_SearchedRecently(self.itemID) then doSearch(self.itemID)
      else AHAdvisor_PreQuote(self.itemID) end
      AHAdvisor_Refresh()
    end)
    b:SetScript("OnEnter", function(self)
      if not self.itemID then return end
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      pcall(GameTooltip.SetItemByID, GameTooltip, self.itemID)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    rowButtons[i] = b
  end

  -- záložky Nákup / Prodej / Moje aukce / Profese: široký pruh pod titulkem; vpravo za nimi velké
  -- „< Zpět“ (vždy na stejném místě, AHAdvisor_Back)
  local BACK_W = 150
  local tabW = math.floor((FRAME_W - 20 - 5 * 8 - BACK_W) / 5)
  AHAdvisor_BackBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  AHAdvisor_BackBtn:SetSize(BACK_W, 36)
  AHAdvisor_BackBtn:SetPoint("TOPLEFT", 10 + 5 * (tabW + 8), -28)
  pcall(AHAdvisor_BackBtn.SetNormalFontObject, AHAdvisor_BackBtn, "FHFontNormal")
  pcall(AHAdvisor_BackBtn.SetHighlightFontObject, AHAdvisor_BackBtn, "FHFontHighlight")
  AHAdvisor_BackBtn:SetScript("OnClick", function() AHAdvisor_Back() end)
  local function makeTab(tab, x)
    local t = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    t:SetSize(tabW, 36)
    t:SetPoint("TOPLEFT", 10 + x, -28)
    pcall(t.SetNormalFontObject, t, "FHFontNormalLarge")
    pcall(t.SetHighlightFontObject, t, "FHFontHighlightLarge")
    t:SetScript("OnClick", function() AHAdvisor_SetTab(tab) end)
    return t
  end
  tabBuy = makeTab("buy", 0)
  tabSell = makeTab("sell", tabW + 8)
  tabOwn = makeTab("own", 2 * (tabW + 8))
  AHAdvisor_TabProf = makeTab("prof", 3 * (tabW + 8))
  AHAdvisor_TabSet = makeTab("set", 4 * (tabW + 8))

  -- tabulka prodeje: hlavička + řádky (ve stejném místě jako tabulka nákupu)
  for _, col in ipairs(SELL_COLS) do
    local fs = frame:CreateFontString(nil, "OVERLAY", "FHFontNormal")
    fs:SetPoint("TOPLEFT", 10 + col.x, -top + 4)
    fs:SetSize(col.w, HEAD_H)
    fs:SetJustifyH(col.justify)
    fs:SetText(tx(col.label))
    fs:Hide()
    sellHeader[#sellHeader + 1] = fs
  end
  for i = 1, MAX_ROWS_UI do
    local b = CreateFrame("Button", nil, frame)
    b:SetSize(FRAME_W - 20, ROW_H - 2)
    b:SetPoint("TOPLEFT", 10, -(top + HEAD_H + 2) - (i - 1) * ROW_H)
    if i % 2 == 0 then
      local stripe = b:CreateTexture(nil, "BACKGROUND")
      stripe:SetAllPoints()
      stripe:SetColorTexture(1, 1, 1, 0.04)
    end
    b.sel = b:CreateTexture(nil, "BORDER")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.22)
    b.sel:Hide()
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.10)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(ROW_H - 4, ROW_H - 4)
    b.icon:SetPoint("LEFT", 2, 0)
    b.cells = {}
    for _, col in ipairs(SELL_COLS) do
      if col.key == "price" then
        -- cena = tlačítko: klik přepne Normální / Dráž (AHAdvisor_CyclePriceMode, 2.12.); b.cells.price:SetText
        -- dál funguje (tlačítko umí SetText)
        local pb = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
        pb:SetSize(col.w, ROW_H - 2)
        pb:SetPoint("LEFT", col.x, 0)
        pcall(pb.SetNormalFontObject, pb, "FHFontHighlightRow")   -- 2 řádky: nejvýš 13 bodů (4.12.)
        pcall(pb.SetHighlightFontObject, pb, "FHFontHighlightRow")
        pb:SetScript("OnClick", function(self) AHAdvisor_CyclePriceMode(self:GetParent().itemID) end)
        b.cells.price = pb
      elseif col.key ~= "dur" and col.key ~= "act" then
        local fs = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
        fs:SetPoint("LEFT", col.x, 0)
        fs:SetWidth(col.w)
        fs:SetJustifyH(col.justify)
        fs:SetWordWrap(false)
        b.cells[col.key] = fs
      elseif col.key == "dur" then
        b.durBtn = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
        b.durBtn:SetSize(col.w, ROW_H - 2)
        b.durBtn:SetPoint("LEFT", col.x, 0)
        -- menší písmo: 2 řádky „24h“ a šance prodeje „2/3 dní“
        pcall(b.durBtn.SetNormalFontObject, b.durBtn, "FHFontNormalRow")
        pcall(b.durBtn.SetHighlightFontObject, b.durBtn, "FHFontHighlightRow")
        b.durBtn:SetScript("OnClick", function(self) AHAdvisor_CycleDuration(self:GetParent().itemID) end)
      else
        b.actBtn = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
        b.actBtn:SetSize(col.w, ROW_H - 2)
        b.actBtn:SetPoint("LEFT", col.x, 0)
        -- menší písmo, ať se vejdou 2 řádky: „VYSTAVIT 2 ks“ a záloha
        pcall(b.actBtn.SetNormalFontObject, b.actBtn, "FHFontNormalRow")
        pcall(b.actBtn.SetHighlightFontObject, b.actBtn, "FHFontHighlightRow")
        b.actBtn:SetScript("OnClick", function(self) AHAdvisor_RowSell(self:GetParent().itemID) end)
      end
    end
    b:SetScript("OnClick", function(self)
      if state.armed and state.armed.itemID ~= self.itemID then state.armed = nil end
      state.selected, state.mode, state.status = self.itemID, "sell", ""
      AHAdvisor_Refresh()
    end)
    b:SetScript("OnEnter", function(self)
      if not self.itemID then return end
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      pcall(GameTooltip.SetItemByID, GameTooltip, self.itemID)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:Hide()
    sellRows[i] = b
  end

  -- tabulka mých aukcí
  for _, col in ipairs(OWN_COLS) do
    local fs = frame:CreateFontString(nil, "OVERLAY", "FHFontNormal")
    fs:SetPoint("TOPLEFT", 10 + col.x, -top + 4)
    fs:SetSize(col.w, HEAD_H)
    fs:SetJustifyH(col.justify)
    fs:SetText(tx(col.label))
    fs:Hide()
    ownHeader[#ownHeader + 1] = fs
  end
  for i = 1, MAX_ROWS_UI do
    local b = CreateFrame("Button", nil, frame)
    b:SetSize(FRAME_W - 20, ROW_H - 2)
    b:SetPoint("TOPLEFT", 10, -(top + HEAD_H + 2) - (i - 1) * ROW_H)
    if i % 2 == 0 then
      local stripe = b:CreateTexture(nil, "BACKGROUND")
      stripe:SetAllPoints()
      stripe:SetColorTexture(1, 1, 1, 0.04)
    end
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(ROW_H - 4, ROW_H - 4)
    b.icon:SetPoint("LEFT", 2, 0)
    b.sel = b:CreateTexture(nil, "BORDER")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.22)
    b.sel:Hide()
    -- klik na řádek = graf ceny toho itemu s tvou cenou a zbývající dobou aukce; znovu klik = souhrn
    b:SetScript("OnClick", function(self) AHAdvisor_OwnSelect(self) end)
    b.cells = {}
    for _, col in ipairs(OWN_COLS) do
      local fs = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
      fs:SetPoint("LEFT", col.x, 0)
      fs:SetWidth(col.w)
      fs:SetJustifyH(col.justify)
      fs:SetWordWrap(false)
      b.cells[col.key] = fs
    end
    b.cancel = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
    b.cancel:SetSize(70, ROW_H - 6)
    b.cancel:SetPoint("LEFT", 1000, 0)
    b.cancel:SetText("Zrušit")
    b.cancel:SetScript("OnClick", function(self) AHAdvisor_CancelClick(self:GetParent()) end)
    b.cancel:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      GameTooltip:SetText(tx("Zrušit aukci"))
      GameTooltip:AddLine(tx("Klikni dvakrát (podruhé „Opravdu?“). Záloha propadne, item přijde poštou."), 1, 1, 1, true)
      GameTooltip:Show()
    end)
    b.cancel:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b.cancel:Hide()
    b:SetScript("OnEnter", function(self)
      if not self.itemID then return end
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      pcall(GameTooltip.SetItemByID, GameTooltip, self.itemID)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:Hide()
    ownRows[i] = b
  end

  local dTop = top + HEAD_H + 8 + MAX_ROWS_UI * ROW_H
  local sep = frame:CreateTexture(nil, "ARTWORK")
  sep:SetColorTexture(1, 0.82, 0, 0.35)
  sep:SetPoint("TOPLEFT", 10, -dTop)
  sep:SetPoint("TOPRIGHT", -10, -dTop)
  sep:SetHeight(1)
  AHAdvisor_Sep = sep   -- v Nastavení schovaná (řádky nastavení sahají níž, 3.12.)

  detailIcon = frame:CreateTexture(nil, "ARTWORK")
  detailIcon:SetSize(40, 40)
  detailIcon:SetPoint("TOPLEFT", 12, -(dTop + 8))

  -- graf ceny (místo textu detailu, přepíná tlačítko vpravo nahoře)
  chart.btn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
  chart.btn:SetSize(130, 22)
  chart.btn:SetPoint("TOPRIGHT", -10, -(dTop + 6))
  chart.btn:SetScript("OnClick", function()
    if state.tab == "prof" then AHAdvisor_ProfChartStep() return end
    if state.tab == "own" then state.ownSel = nil else state.chart = not state.chart end
    AHAdvisor_Refresh()
  end)
  chart.btn:Hide()
  chart.box = CreateFrame("Frame", nil, frame)
  chart.box:SetSize(CHART_W, CHART_H)
  chart.box:SetPoint("TOPLEFT", CHART_X, -(dTop + 34))
  local cbg = chart.box:CreateTexture(nil, "BACKGROUND")
  cbg:SetAllPoints()
  cbg:SetColorTexture(1, 1, 1, 0.04)
  chart.title = chart.box:CreateFontString(nil, "OVERLAY", "FHFontNormalSmall")
  chart.title:SetPoint("BOTTOMLEFT", chart.box, "TOPLEFT", -50, 17)   -- pod ním řádek doby aukce
  chart.yTop = chart.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  chart.yTop:SetPoint("TOPRIGHT", chart.box, "TOPLEFT", -4, 0)
  chart.yMid = chart.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  chart.yMid:SetPoint("RIGHT", chart.box, "LEFT", -4, 0)
  local y0 = chart.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  y0:SetPoint("BOTTOMRIGHT", chart.box, "BOTTOMLEFT", -4, 0)
  y0:SetText("0")
  for i = 1, 120 do
    local b = chart.box:CreateTexture(nil, "ARTWORK")
    b:Hide()
    chart.bars[i] = b
  end
  for i = 1, 16 do
    local d = chart.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
    d:Hide()
    chart.days[i] = d
  end
  local colors = { buy = { 0.2, 1, 0.2 }, sell = { 1, 0.82, 0 }, list = { 1, 0.5, 0.15 }, bought = { 0.4, 0.7, 1 },
                   now = { 1, 1, 1 } }
  -- popisky vedle sebe, ať se nepřekrývají
  local dx = { buy = 0, sell = 150, list = 300, bought = 450, now = 600 }
  for key, c in pairs(colors) do
    local line = chart.box:CreateTexture(nil, "OVERLAY")
    line:SetColorTexture(c[1], c[2], c[3], 0.9)
    line:Hide()
    local label = chart.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
    label:SetTextColor(c[1], c[2], c[3])
    label:Hide()
    chart.refs[key] = { line = line, label = label, dx = dx[key] }
  end
  -- „kam by sahala tvoje aukce“: pruh + svislá čára začátku pro stejný čas před 1–3 dny
  chart.win = {}
  for i = 1, 3 do
    local band = chart.box:CreateTexture(nil, "BACKGROUND", nil, 1)
    band:SetColorTexture(0.3, 1, 0.9, 0.10)
    band:Hide()
    local edge = chart.box:CreateTexture(nil, "OVERLAY")
    edge:SetColorTexture(0.3, 1, 0.9, 0.8)
    edge:Hide()
    chart.win[i] = { band = band, edge = edge }
  end
  chart.winEnd = chart.box:CreateTexture(nil, "OVERLAY")   -- konec aukce (před 1 dnem), výraznější
  chart.winEnd:SetColorTexture(0.3, 1, 0.9, 1)
  chart.winEnd:Hide()
  -- popisek doby aukce: řádek nad grafem, pod nadpisem (nadpis posunutý výš)
  chart.winLabel = chart.box:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  chart.winLabel:SetTextColor(0.3, 1, 0.9)
  chart.winLabel:SetJustifyH("LEFT")
  chart.winLabel:SetPoint("BOTTOMLEFT", chart.box, "TOPLEFT", -50, 3)
  chart.winLabel:SetWidth(CHART_W - 90)
  chart.winLabel:SetWordWrap(false)
  chart.winLabel:Hide()
  chart.box:Hide()

  -- zjednodušený detail: 2 řádky velkým písmem (co to je, co teď), detail pod nimi (AHAdvisor_DetailLayout)
  AHAdvisor_DetailBig = frame:CreateFontString(nil, "OVERLAY", "FHFontHighlightLarge")
  AHAdvisor_DetailBig:SetPoint("TOPLEFT", 60, -(dTop + 8))
  AHAdvisor_DetailBig:SetPoint("TOPRIGHT", -10, -(dTop + 8))
  AHAdvisor_DetailBig:SetJustifyH("LEFT")
  AHAdvisor_DetailBig:SetJustifyV("TOP")
  AHAdvisor_DetailBig:SetSpacing(6)
  AHAdvisor_DetailBig:Hide()
  detail = frame:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  detail:SetPoint("TOPLEFT", 60, -(dTop + 8))
  detail:SetPoint("TOPRIGHT", -10, -(dTop + 8))
  detail:SetSpacing(3)
  detail:SetJustifyH("LEFT")
  detail:SetJustifyV("TOP")

  -- Moje aukce: součtový řádek hned pod tabulkou, zarovnaný na sloupce
  ownSumRow = CreateFrame("Frame", nil, frame)
  ownSumRow:SetSize(FRAME_W - 20, 20)
  ownSumRow:SetPoint("TOPLEFT", 10, -(dTop + 3))
  ownSumRow.cells = {}
  for _, col in ipairs(OWN_COLS) do
    local fs = ownSumRow:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    fs:SetPoint("LEFT", col.x, 0)
    fs:SetWidth(col.w)
    fs:SetJustifyH(col.justify)
    fs:SetWordWrap(false)
    ownSumRow.cells[col.key] = fs
  end
  ownSumRow:Hide()

  -- Moje aukce: 3 přehledové boxy (Na aukci | Prodáno – v poště | Celkem)
  local gap = 10
  local boxW = math.floor((FRAME_W - 20 - 2 * gap) / 3)
  for i = 1, 3 do
    local box = CreateFrame("Frame", nil, frame)
    box:SetSize(boxW, 104)
    box:SetPoint("TOPLEFT", 10 + (i - 1) * (boxW + gap), -(dTop + 30))
    local bgt = box:CreateTexture(nil, "BACKGROUND")
    bgt:SetAllPoints()
    bgt:SetColorTexture(1, 1, 1, i == 3 and 0.08 or 0.04)
    box.title = box:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
    box.title:SetPoint("TOPLEFT", 12, -8)
    box.labels, box.values = {}, {}
    for j = 1, 3 do
      local y = -36 - (j - 1) * 24
      local l = box:CreateFontString(nil, "OVERLAY", j == 3 and "FHFontNormal" or "FHFontHighlight")
      l:SetPoint("TOPLEFT", 12, y)
      local v = box:CreateFontString(nil, "OVERLAY", j == 3 and "FHFontHighlightLarge" or "FHFontHighlight")
      v:SetPoint("TOPRIGHT", -12, y)
      v:SetJustifyH("RIGHT")
      box.labels[j], box.values[j] = l, v
    end
    box:Hide()
    ownBoxes[i] = box
  end
  ownNote = frame:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  ownNote:SetPoint("TOPLEFT", 14, -(dTop + 142))
  ownNote:SetPoint("TOPRIGHT", -14, -(dTop + 142))
  ownNote:SetJustifyH("LEFT")
  ownNote:SetSpacing(3)
  ownNote:Hide()

  -- spodní lišta: obnovit ceny | velké akční tlačítko (co udělá, píše samo) | další item
  local bPrices = makeButton(frame, "Obnovit ceny", 140, function()
    if state.tab == "own" then queryOwned() end   -- v „Moje aukce“ i stav aukcí (prodáno / zbývá)
    state.regroup = true
    AHAdvisor_Prices()
  end)
  bPrices:SetPoint("BOTTOMLEFT", 10, 10)
  -- 4.12.: normální písmo -> „Obnovit ceny“ na 1 řádek (velké se zalomilo a lezlo přes okraj tlačítka)
  pcall(bPrices.SetNormalFontObject, bPrices, "FHFontNormal")
  pcall(bPrices.SetHighlightFontObject, bPrices, "FHFontHighlight")
  bNext = makeButton(frame, "Další item", 140, function() AHAdvisor_Next() end)
  bNext:SetPoint("BOTTOMRIGHT", -10, 10)
  -- Jen koupitelné / Min. zisk / Min. výnos jsou v záložce Nastavení (1.12.); místo nich velké „Graf ceny“
  chart.btn:ClearAllPoints()
  chart.btn:SetSize(190, 40)
  chart.btn:SetPoint("LEFT", bPrices, "RIGHT", 10, 0)
  pcall(chart.btn.SetNormalFontObject, chart.btn, "FHFontNormalLarge")
  pcall(chart.btn.SetHighlightFontObject, chart.btn, "FHFontHighlightLarge")
  -- „Víc“ / „Méně“: celý detail vybraného itemu, nebo zjednodušený (výchozí)
  AHAdvisor_MoreBtn = makeButton(frame, "Víc", 110, function()
    state.detailMore = not state.detailMore
    AHAdvisor_Refresh()
  end)
  AHAdvisor_MoreBtn:SetPoint("LEFT", chart.btn, "RIGHT", 10, 0)
  AHAdvisor_MoreBtn:Hide()
  bAction = makeButton(frame, "Akce", 10, function() AHAdvisor_Main() end)
  bAction:SetPoint("LEFT", AHAdvisor_MoreBtn, "RIGHT", 10, 0)
  bAction:SetPoint("RIGHT", bNext, "LEFT", -10, 0)
  -- text akce se drží uvnitř tlačítka: nejvýš 2 řádky, zbytek „…“ (2.12.: dlouhé „VYSTAVIT … záloha …
  -- 0/3 dní by se neprodalo“ přetékalo přes Graf ceny i Další item)
  local afs = bAction:GetFontString()
  if afs then
    afs:ClearAllPoints()
    afs:SetPoint("LEFT", bAction, "LEFT", 8, 0)
    afs:SetPoint("RIGHT", bAction, "RIGHT", -8, 0)
    pcall(afs.SetWordWrap, afs, true)
    pcall(afs.SetMaxLines, afs, 2)
    pcall(afs.SetSpacing, afs, 0)
  end
  -- akční tlačítko začíná hned za posledním viditelným tlačítkem vlevo (Víc / Graf ceny / Obnovit ceny),
  -- ať nezůstává díra, když je Víc nebo graf schovaný
  -- v Profesi: vlevo Postava / < Zpět, vpravo „Kolikrát vyrobit“ místo Další item
  function AHAdvisor_ActionLayout()
    local left = (AHAdvisor_MoreBtn:IsShown() and AHAdvisor_MoreBtn) or (chart.btn:IsShown() and chart.btn)
    for _, b in ipairs(AHAdvisor_ProfBtnLeft or {}) do if not left and b:IsShown() then left = b end end
    left = left or bPrices
    local pr = AHAdvisor_ProfBtnRight
    local right = (pr and pr:IsShown() and pr) or bNext
    if bAction._left == left and bAction._right == right then return end
    bAction._left, bAction._right = left, right
    bAction:ClearAllPoints()
    bAction:SetPoint("LEFT", left, "RIGHT", 10, 0)
    bAction:SetPoint("RIGHT", right, "LEFT", -10, 0)
  end
  -- Moje aukce: kdy se vrátit zkontrolovat (dole vedle Obnovit ceny – tam je v té záložce prázdno;
  -- pod boxy byl malý a s otevřeným grafem schovaný, 1.12.)
  -- 4.12.: normální písmo, nejvýš 2 řádky (velké se při písmu 17 zalomilo na 3 a kreslilo přes „Výprodej“)
  AHAdvisor_CheckFS = frame:CreateFontString(nil, "OVERLAY", "FHFontNormal")
  AHAdvisor_CheckFS:SetPoint("LEFT", bPrices, "RIGHT", 16, 0)
  AHAdvisor_CheckFS:SetWidth(FRAME_W - 10 - 140 - 16 - 16)
  AHAdvisor_CheckFS:SetJustifyH("LEFT")
  AHAdvisor_CheckFS:SetWordWrap(true)
  if AHAdvisor_CheckFS.SetMaxLines then pcall(AHAdvisor_CheckFS.SetMaxLines, AHAdvisor_CheckFS, 2) end
  AHAdvisor_CheckFS:Hide()
  AHAdvisor_ProfBuild(top)   -- záložka Profese (konec souboru)
  AHAdvisor_SetBuild(top)    -- záložka Nastavení (konec souboru)

  -- obnova zobrazení (odpočty, čas) každých 15 s, jen když je panel vidět; nic neposílá na aukci
  local acc = 0
  frame:SetScript("OnUpdate", function(_, elapsed)
    acc = acc + elapsed
    if acc >= 15 then
      acc = 0
      AHAdvisor_Refresh()
    end
  end)

  frame:Hide()
end

-- celá obrazovka (výchozí, 1.12.): měřítko tak, aby panel vyplnil okno hry (podle šířky i výšky), uprostřed
function AHAdvisor_ApplyFit()
  if not frame or DB.fit == false then return false end
  return FH.FitScale(frame, frame:GetWidth(), frame.GetHeight and frame:GetHeight())
end

-- herní okno aukce pod panelem přes celou obrazovku: neviditelné a mimo obrazovku (2.12.: kurzor ovladače
-- na něj šipkami přeskakoval – na aukce schované pod panelem). Okno zůstane otevřené (zavřením by se
-- zavřela aukce), nákupy jdou přes C_AuctionHouse. Vrátí se při menším okně / zavření panelu (X).
function AHAdvisor_BlizzAH(hide)
  FH.HideOffscreen(AuctionHouseFrame, hide, function() return frame and frame:IsShown() end)
end
-- ConsolePort (kurzor ovladače na Decku, 2.12.): kurzor skákal na okna POD panelem (herní aukce, batohy…).
-- Dokud je panel přes celou obrazovku, má kurzor jen naše okna (společné s modulem Profese, Common.lua).
function AHAdvisor_CursorFocus(on)
  return FH.CursorFocus(frame, on)
end

-- uklidit jen přes celou obrazovku a při otevřené aukci
function AHAdvisor_BlizzAHUpdate()
  local on = frame and frame:IsShown() and DB.fit ~= false and state.open and true or false
  AHAdvisor_BlizzAH(on)
  AHAdvisor_CursorFocus(on)
end

function AHAdvisor_ToggleFit()
  DB.fit = (DB.fit == false) and true or false
  if not AHAdvisor_ApplyFit() and frame then
    frame:SetScale(DB.scale or 1.2)
    frame:ClearAllPoints()
    if DB.pos then frame:SetPoint(DB.pos[1], UIParent, DB.pos[2], DB.pos[3], DB.pos[4]) else frame:SetPoint("CENTER") end
  end
  if AHAdvisor_FitBtn then AHAdvisor_FitBtn:SetText(tx(DB.fit == false and "Celá obrazovka" or "Menší okno")) end
  AHAdvisor_BlizzAHUpdate()
end

local function showUI()
  buildUI()
  frame:SetScale(DB.scale or 1.2)
  frame:ClearAllPoints()
  if AHAdvisor_ApplyFit() then
    -- vyplněno, pozice z tažení se nepoužije
  elseif DB.pos then
    frame:SetPoint(DB.pos[1], UIParent, DB.pos[2], DB.pos[3], DB.pos[4])
  elseif AuctionHouseFrame then
    frame:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 6, 0)
  else
    frame:SetPoint("CENTER")
  end
  if not state.selected then
    -- první VIDITELNÝ řádek (koupitelný), ne první z plánu – ten by se ukázal i bez tlačítka KUP
    local list = itemList()
    state.selected = list[1]
    if state.selected then
      state.mode = autoMode(state.selected)
    end
  end
  frame:Show()
  AHAdvisor_BlizzAHUpdate()   -- herní okno aukce pod panelem uklidit (kurzor ovladače)
  -- máš v bagu něco z plánu -> otevřít rovnou záložku Prodej
  local sList = sellList()
  if #sList > 0 then
    state.tab, state.mode = "sell", "sell"
    if not (state.selected and bagScan(state.selected) > 0) then state.selected = sList[1] end
  else
    state.tab = "buy"
    if state.mode == "sell" then state.mode = "buy" end
  end
  AHAdvisor_Refresh()
end

-- ===== události =====

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")

local EVENTS = {
  "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED",
  "COMMODITY_SEARCH_RESULTS_UPDATED", "ITEM_SEARCH_RESULTS_UPDATED",
  "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE",
  "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED",
  "AUCTION_HOUSE_AUCTION_CREATED", "BAG_UPDATE_DELAYED",
  "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", "AUCTION_HOUSE_BROWSE_RESULTS_ADDED",
  "MAIL_INBOX_UPDATE", "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN",
  "OWNED_AUCTIONS_UPDATED", "PLAYER_LOGOUT", "PLAYER_MONEY", "PLAYER_ENTERING_WORLD",
  -- potvrzení nákupu kusové aukce ze serveru (co klient nezná, se jen nezaregistruje)
  "AUCTION_HOUSE_PURCHASE_COMPLETED", "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION", "CHAT_MSG_SYSTEM",
  "AUCTION_CANCELED",
  -- okno profese (jen čtení receptů, AHAdvisor_ScanProfession)
  "TRADE_SKILL_SHOW", "TRADE_SKILL_UPDATE", "TRADE_SKILL_LIST_UPDATE", "TRADE_SKILL_DATA_SOURCE_CHANGED",
  -- hra dodala informace o itemu (jméno, výkupní cena) – záložka Profese se překreslí
  "GET_ITEM_INFO_RECEIVED",
  -- jen do deníku chyb (AHAdvisor_LogEvent): červené hlášky hry, chyby aukce
  "UI_ERROR_MESSAGE", "AUCTION_HOUSE_SHOW_ERROR",
  -- obchodník: materiál na recepty (AHAdvisor_VendorEvent)
  "MERCHANT_SHOW", "MERCHANT_UPDATE", "MERCHANT_CLOSED",
  -- Merchant's Favor a reputace tábora obchodníků (AHAdvisor_FavorScan)
  "CURRENCY_DISPLAY_UPDATE", "UPDATE_FACTION",
  -- výbava postavy (AHAdvisor_GearScan: „Pro tebe“ u receptů)
  "PLAYER_EQUIPMENT_CHANGED", "PLAYER_LEVEL_UP",
}

-- výsledky „Ceny“ (SearchForItemKeys) chodí jako browse results
-- všechny dávky cen hotové (i ty opakované): stav, přeskupení „Koupitelné nahoře“, přesné nabídky
function AHAdvisor_PricesDone()
  local miss = 0
  for _ in pairs(state.pricesMissing or {}) do miss = miss + 1 end
  if state.priceT0 then
    AHAdvisor_Timing("prices", state.priceTotal or 0, GetTime() - state.priceT0, { missing = miss })
    state.priceT0 = nil
  end
  if miss > 0 then
    state.status = string.format("Bez aktuální ceny: %d itemů (hra neodpověděla) – klikni Obnovit ceny.", miss)
  elseif state.status:find("^Zjišťuji aktuální ceny") or state.status:find("^Aukce je zaneprázdněná") then
    state.status = ""
  end
  -- ceny jsou načtené -> přeskupit „Koupitelné nahoře“, ale jen po otevření AH / „Obnovit ceny“ /
  -- kliku na hlavičku (state.regroup); načítání při posouvání tabulky pořadí neměnit
  if state.regroup then
    state.regroup = nil
    AHAdvisor_FreezeBuyable()
    state.scroll = 0
  end
  if AHAdvisor_Refresh then AHAdvisor_Refresh() end
  -- přesné nabídky jen pro řádky s tlačítkem KUP (ty, které v Nákupu vidíš), nejdřív z plánu; skryté
  -- (výnos / zisk pod minimem, drahé, nemáš peníze) až po kliknutí. Dohledání u nich hlavně odhalí
  -- ztrátový nákup (pak KUP zmizí). 2.12.: dřív všechno pod limitem, 10–25 itemů po ~0,8 s.
  -- Kusy (aukce s cenou z přehledu jen orientační) KUP bez hledání nemají -> stačí výnos a zisk.
  local ids, seen = {}, {}
  local function want(id)
    local m = state.market[id]
    if seen[id] or not (DATA.items[id] and m and m.min) then return end
    local ok
    if m.approx then
      ok = AHAdvisor_RoiOk(id) and AHAdvisor_ExpTotal(id) >= AHAdvisor_MinProfit()
    else
      ok = AHAdvisor_CanBuy(id)
    end
    if ok then seen[id] = true; ids[#ids + 1] = id end
  end
  -- jen pro záložku, na kterou koukáš (2.12.): Nákup = řádky s KUP, Prodej = věci v bagu (cena
  -- vystavení podle fronty), Moje aukce / Profese = nic (stačí nejnižší cena z přehledu)
  if state.tab == "buy" then
    if AHAdvisor_PlanList then for _, id in ipairs((AHAdvisor_PlanList())) do want(id) end end
    for _, id in ipairs(fullList()) do want(id) end
    -- 4.12.: nejdřív nejvýhodnější (nejhlouběji pod limitem) – ty ostatní vykoupí nejrychleji
    table.sort(ids, function(x, y)
      local dx, dy = AHAdvisor_UnderLimit(x), AHAdvisor_UnderLimit(y)
      if dx ~= dy then return dx > dy end
      return x < y
    end)
    queueScan(ids, nil)
  elseif state.tab == "sell" then
    queueScan({}, AHAdvisor_SellList and AHAdvisor_SellList() or nil, SCAN_MAX)
  end
end

local function readBrowseResults()
  if not state.pricesPending then return end
  local ok, results = pcall(C_AuctionHouse.GetBrowseResults)
  if not ok or not results then return end
  -- opožděná odpověď na starší (už znovu poslanou) dávku: nic z ní nepatří k té čekající -> ignorovat
  -- (jinak by se čekající itemy chybně označily „nikdo neprodává“)
  local match = 0
  for _, r in ipairs(results) do
    local id = r.itemKey and r.itemKey.itemID
    if id and state.pricesPending[id] then match = match + 1 end
  end
  if match == 0 and #results > 0 then return end
  local now = GetTime()
  state.browse = state.browse or {}
  -- nabídky komodity (hledání) do 15 min staré a přehled od té doby beze změny (stejná nejnižší cena
  -- i množství) -> platí dál, znovu se nehledají (2.12.: dohledávání 15–40 s při každém Obnovit ceny).
  -- Jen komodity: nákup cenu stejně ověří u serveru; u kusů by se změnila čísla aukcí.
  local function unchanged(id, min, qty)
    local x = state.results[id]
    if x and x.kind == "commodity" and x.bsnap and now - (x.scanT or x.t) <= 900
        and x.bsnap.min == min and x.bsnap.qty == qty then
      x.t = now
      if state.market[id] then state.market[id].t = now end
      return true
    end
  end
  local got = {}   -- itemy z téhle dávky (ověřování hned, scanAdd)
  for _, r in ipairs(results) do
    local id = r.itemKey and r.itemKey.itemID
    if id and state.pricesPending[id] then
      got[#got + 1] = id
      local min, qty = (r.totalQuantity or 0) > 0 and r.minPrice or nil, r.totalQuantity or 0
      state.browse[id] = { min = min, qty = qty, t = now }
      AHAdvisor_PriceSeen(id, min, qty)
      -- čerstvé výsledky hledání jsou přesnější (bez tvých aukcí a aukcí jen na přihoz) – nepřepisovat
      if not unchanged(id, min, qty) and not freshResults(id) then
        -- u jednotlivých kusů (zjištěno dřívějším hledáním) je cena z přehledu jen orientační
        local approx = DB.kinds and DB.kinds[id] == "item" or nil
        state.market[id] = { min = min, qty = qty, t = now, approx = approx }
      end
      state.pricesPending[id] = nil
    end
  end
  -- itemy, které ve výsledcích nejsou, teď na aukci nikdo neprodává
  for id in pairs(state.pricesPending) do
    state.browse[id] = { min = nil, qty = 0, t = now }
    AHAdvisor_PriceSeen(id, nil, 0)
    if not unchanged(id, nil, 0) and not freshResults(id) then state.market[id] = { min = nil, qty = 0, t = now } end
  end
  state.pricesPending = nil
  -- zbývají další dávky (nebo odložené na konec): poslat další po krátké pauze; jinak hotovo
  if (state.pricesRest or (state.pricesLater and #state.pricesLater > 0)) and C_Timer and C_Timer.After then
    -- 4.12.: co z dávky jde koupit, ověřit hned (ne až po všech dávkách) – KUP u nejbližších dřív
    if state.tab == "buy" and state.pricesTab == "buy" then scanAdd(got) end
    C_Timer.After(0.5, function() if state.open and not state.pricesPending then AHAdvisor_PriceChunk() end end)
    return
  end
  AHAdvisor_PricesDone()
end

ev:SetScript("OnEvent", function(self, event, a1, a2, a3)
  -- deník chyb dřív, než handler smaže stav nákupu (konec souboru, AHAdvisor_LogEvent)
  if AHAdvisor_LogEvent and AHAdvisor_LogEvent(event, a1, a2, a3) then return end
  -- obchodník: panel materiálu na recepty (konec souboru, AHAdvisor_VendorEvent)
  if event:find("^MERCHANT_") then
    if AHAdvisor_VendorEvent then AHAdvisor_VendorEvent(event) end
    return
  end
  if event == "CURRENCY_DISPLAY_UPDATE" or event == "UPDATE_FACTION" then
    pcall(AHAdvisor_FavorScan)
    if AHAdvisor_Vend.open then pcall(AHAdvisor_VFavDraw) end   -- u obchodníka: zbývající Favor po nákupu
    return
  end
  if event == "PLAYER_EQUIPMENT_CHANGED" or event == "PLAYER_LEVEL_UP" then
    -- převlékání = víc událostí za sebou -> přečíst jednou, za 1 s (level se po PLAYER_LEVEL_UP projeví až pak)
    if not state.gearPending and C_Timer and C_Timer.After then
      state.gearPending = true
      C_Timer.After(1, function() state.gearPending = nil; state.gearTries = 0; pcall(AHAdvisor_GearScan) end)
    end
    return
  end
  if event == "BAG_UPDATE_DELAYED" then
    pcall(AHAdvisor_BagDiag)
    if AHAdvisor_VendorEvent then AHAdvisor_VendorEvent(event) end
  end
  if event:find("^TRADE_SKILL_") then
    if AHAdvisor_ProfEvent then AHAdvisor_ProfEvent() end   -- jen čtení receptů (konec souboru)
    return
  end
  if event == "GET_ITEM_INFO_RECEIVED" then
    if AHAdvisor_ProfInfoEvent then AHAdvisor_ProfInfoEvent() end
    return
  end
  if event == "ADDON_LOADED" then
    -- od 3.12. je AH modul součástí addonu ForeverHelper (data dál v AHAdvisorDB)
    if a1 ~= "AHAdvisor" and a1 ~= "ForeverHelper" then return end
    AHAdvisorDB = AHAdvisorDB or {}
    DB = AHAdvisorDB
    pcall(AHAdvisor_GearTooltipInit)   -- 4.12.: řádek „ForeverHelper: vylepšení +N %“ v tooltipu itemů
    if DB.fontSmall and FH.SetSmallFont then pcall(FH.SetSmallFont, DB.fontSmall) end   -- Nastavení -> Velikost písma
    -- společný deník z PC (Data.lua -> manualLedger: zápisy z PC i Decku + ruční), každý jen jednou
    -- podle "mid"; záznam, který už v deníku je (vlastní obchod tohohle zařízení), se nepřidá znovu
    DB.manualSeen = DB.manualSeen or {}
    DB.ledger = DB.ledger or {}
    do
      local function lkey(e)
        return table.concat({ tostring(e.kind), tostring(e.t), tostring(e.itemID), tostring(e.name), tostring(e.qty),
          tostring(e.unit and math.floor(e.unit * 100 + 0.5)), tostring(e.money) }, "|")
      end
      local have = {}
      for _, e in ipairs(DB.ledger) do
        local k = lkey(e)
        have[k] = (have[k] or 0) + 1
      end
      local added = 0
      for _, e in ipairs((AHAdvisorData and AHAdvisorData.manualLedger) or {}) do
        if e.mid and not DB.manualSeen[e.mid] then
          DB.manualSeen[e.mid] = true
          local k = lkey(e)
          if (have[k] or 0) > 0 then
            have[k] = have[k] - 1          -- už ho mám
          else
            local copy = {}
            for kk, v in pairs(e) do copy[kk] = v end
            table.insert(DB.ledger, copy)
            added = added + 1
          end
        end
      end
      if added > 0 then
        table.sort(DB.ledger, function(a, b) return (a.t or "") < (b.t or "") end)
        P("do deníku doplněno " .. added .. " záznamů z druhého zařízení / PC")
      end
    end
    -- zdvojené prodeje (stejná zpráva zapsaná znovu po vybrání peněz, s money = 0) smazat
    do
      local keep = {}
      for _, e in ipairs(DB.ledger or {}) do
        local dup = false
        if e.kind == "sale" and (e.money or 0) == 0 and e.gross then
          for _, o in ipairs(DB.ledger) do
            if o ~= e and o.kind == "sale" and (o.money or 0) > 0 and o.name == e.name and o.gross == e.gross
                and o.t == e.t then dup = true break end
          end
        end
        if not dup then keep[#keep + 1] = e end
      end
      DB.ledger = keep
    end
    -- oprava starších prodejů ze pošty se špatným počtem kusů: počet = hrubá částka / cena za kus z vystavení
    for _, e in ipairs(DB.ledger or {}) do
      if e.kind == "sale" and e.gross and e.itemID then
        for j = #DB.ledger, 1, -1 do
          local p = DB.ledger[j]
          if p.kind == "post" and p.itemID == e.itemID and (p.unit or 0) > 0 then
            local q = e.gross / p.unit
            local r = math.floor(q + 0.5)
            if r >= 1 and math.abs(q - r) < 0.01 and r ~= e.qty then e.qty = r end
            break
          end
        end
      end
    end
    -- jednorázově: nové výchozí řazení podle „Zisk celkem“ (největší nahoře)
    if not DB.sortV2 then DB.sortKey, DB.sortDesc, DB.sortV2 = "total", nil, true end
    for _, e in ipairs(EVENTS) do pcall(self.RegisterEvent, self, e) end
    pcall(AHAdvisor_HookPurchases)
    return
  end

  -- systémových zpráv chodí hodně: jen zkusit potvrdit nákup, nic dalšího
  if event == "CHAT_MSG_SYSTEM" then
    if AHAdvisor_OnSystemMsg(a1) and state.open then AHAdvisor_Refresh() end
    return
  end

  -- ladění: /aha debug – vypisuje události aukce do chatu
  if DB and DB.debug and event ~= "BAG_UPDATE_DELAYED" and event ~= "MAIL_INBOX_UPDATE" then
    local a = state.armed
    P(string.format("|cff888888[dbg] %s %s %s | armed=%s ready=%s|r", event, tostring(a1), tostring(a2),
      a and (a.kind .. ":" .. tostring(a.itemID) .. "x" .. tostring(a.qty)) or "nil", a and tostring(a.ready) or "-"))
  end

  if event == "MAIL_INBOX_UPDATE" then
    pcall(scanMail)
    pcall(AHAdvisor_TransitScanInbox)
    pcall(AHAdvisor_InboxGold)
    return
  end

  if event == "PLAYER_LOGOUT" then   -- i při /reload, těsně před uložením SavedVariables
    -- při /reload hra občas hlásí 0 zlata (a prázdné bagy) -> nepřepisovat platnou peněženku nulou;
    -- skutečnou nulu (poslal jsi všechno zlato poštou) už uložil PLAYER_MONEY
    if (GetMoney() or 0) > 0 then pcall(AHAdvisor_SaveWallet) end
    pcall(AHAdvisor_TransitSettle)
    -- okna vyřazená z kurzoru ConsolePortu vrátit dřív, než si ConsolePort uloží nastavení
    pcall(AHAdvisor_CursorFocus, false)
    return
  end

  -- zlato se změnilo (poslal / vybral zlato z pošty mezi postavami, nákup, prodej u vendora…):
  -- peněženku uložit hned, jinak by poslané zlato v rozpočtu na PC bylo u obou postav (29.11.)
  if event == "PLAYER_MONEY" then
    pcall(AHAdvisor_SaveWallet)
    return
  end

  -- po přihlášení / reloadu peněženku obnovit (i s nulou), až se načtou bagy – jinak by u postavy,
  -- která odešla s 0 zlata, zůstala stará částka
  if event == "PLAYER_ENTERING_WORLD" then
    if C_Timer and C_Timer.After then
      C_Timer.After(5, function()
        if (numSlots(0) or 0) > 0 then pcall(AHAdvisor_SaveWallet) end
        pcall(AHAdvisor_FavorScan)
        pcall(AHAdvisor_GearScan)
      end)
    end
    return
  end

  if event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
    if a1 == "AHAdvisor" or a1 == "ForeverHelper" then
      state.armed = nil
      -- hra pustí nákup / ověření ceny jen přímo z kliknutí; zavolané jinak (časovač, událost) zablokuje
      state.status = "Hra nedovolila addonu akci bez tvého kliknutí (" .. tostring(a2)
        .. ") – nic se nekoupilo, nic se nestalo. Klikni na KUP znovu."
      P(state.status)
      if state.open then AHAdvisor_Refresh() end
    end
    return
  end

  if event == "AUCTION_HOUSE_SHOW" then
    state.open = true
    state.pendingBuy = nil
    state.regroup = true
    pcall(AHAdvisor_SaveWallet)
    pcall(AHAdvisor_ProbeCommodity)
    showUI()
    -- po otevření aukce jednou načíst aktuální ceny všech řádků (1 dotaz, jen čtení)
    if C_Timer and C_Timer.After then
      -- nejdřív tvoje aukce, pak ceny (ať se načtou i ceny itemů, které máš vystavené)
      C_Timer.After(1.0, function() if state.open then queryOwned() end end)   -- tvoje aukce (jen čtení)
      C_Timer.After(2.5, function() if state.open then AHAdvisor_Prices() end end)
    end
  elseif event == "AUCTION_HOUSE_CLOSED" then
    state.open = false
    state.pricesPending, state.pricesRest, state.pricesLater = nil, nil, nil
    state.profPending = nil
    local ak = state.armed and state.armed.kind
    if ak == "buy-commodity" or ak == "prof-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
    state.armed = nil
    if frame then frame:Hide() end
    return
  elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
    local id = a1
    -- materiál na profese (hledaný z KUP v záložce Profese / item mimo plán)
    if id and (state.profPending == id or (state.tab == "prof" and not item(id))) then
      AHAdvisor_ProfGotResults(id, "commodity")
    end
    if id and item(id) then
      local rows = {}
      local n = C_AuctionHouse.GetNumCommoditySearchResults(id) or 0
      for i = 1, n do
        local info = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
        if info then
          rows[#rows + 1] = {
            unit = info.unitPrice, qty = info.quantity,
            mine = info.containsOwnerItem and (info.numOwnerItems or 0) >= (info.quantity or 0),
            own = info.containsOwnerItem and (info.numOwnerItems or 0) or 0,   -- z toho tvoje kusy
          }
        end
      end
      state.results[id] = { kind = "commodity", rows = rows, t = GetTime() }
      if DB.probe then DB.probe.kinds = DB.probe.kinds or {}; DB.probe.kinds[id] = "commodity" end
      scanGot(id)
      DB.kinds = DB.kinds or {}; DB.kinds[id] = "commodity"
      state.market[id] = { min = lowestOther(rows), qty = 0, t = GetTime() }
      AHAdvisor_PriceSeen(id, state.market[id].min, #rows)
      observe(id, rows)
      if id == state.selected and state.status:find("^Hledám") then state.status = "" end
      if state.pendingBuy == id then
        -- ověření ceny (StartCommoditiesPurchase) hra dovolí jen z kliknutí (30.11.: z události /
        -- časovače „Hra zablokovala UNKNOWN()“) -> jen nabídnout, ověří další klik na KUP
        state.pendingBuy = nil
        if id == state.selected and state.mode == "buy" then
          local q, t = buyEstimate(id, wantUnits(id))
          state.status = (q and q > 0)
            and string.format("Nabídka: %d ks za %s – klikni KUP (ověří cenu), pak KUP znovu (koupí).", q, money(t))
            or "Pod limitem teď nic není."
        end
      end
      if state.pendingSell == id then
        state.pendingSell = nil
        if id == state.selected and state.mode == "sell" then actionSell(id, state.results[id]) end
      end
    end
  elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
    local key = a1
    local id = key and key.itemID
    if id and (state.profPending == id or (state.tab == "prof" and not item(id))) then
      AHAdvisor_ProfGotResults(id, "item", key)
    end
    if id and item(id) then
      local rows = {}
      local n = C_AuctionHouse.GetNumItemSearchResults(key) or 0
      for i = 1, n do
        local info = C_AuctionHouse.GetItemSearchResultInfo(key, i)
        if info and info.buyoutAmount and info.buyoutAmount > 0 then
          -- u jednotlivých kusů je každá aukce 1 kus za buyoutAmount; pole quantity tu na Forever
          -- NEznamená počet kusů (ve hře: aukce 7s01 měla quantity 25, ale přišel 1 scroll)
          rows[#rows + 1] = {
            unit = info.buyoutAmount, qty = 1,
            buyout = info.buyoutAmount, auctionID = info.auctionID,
            mine = info.containsOwnerItem,
          }
        end
      end
      state.results[id] = { kind = "item", rows = rows, t = GetTime() }
      if DB.probe then DB.probe.kinds = DB.probe.kinds or {}; DB.probe.kinds[id] = "item" end
      scanGot(id)
      DB.kinds = DB.kinds or {}; DB.kinds[id] = "item"
      -- opravit staré zápisy v deníku: nákup jedné aukce zapsaný jako „25 ks za 28c“ = 1 ks za 7s01
      for _, e in ipairs(DB.ledger or {}) do
        if e.itemID == id and e.kind == "buy" and (e.qty or 1) > 1 then
          e.unit, e.qty = math.floor(e.qty * e.unit + 0.5), 1
        end
      end
      AHAdvisor_BoughtFlush()
      state.market[id] = { min = lowestOther(rows), qty = 0, t = GetTime() }
      AHAdvisor_PriceSeen(id, state.market[id].min, #rows)
      observe(id, rows)
      if id == state.selected and state.status:find("^Hledám") then state.status = "" end
      if state.pendingBuy == id then
        state.pendingBuy = nil
        if id == state.selected and state.mode == "buy" then actionBuy(id, state.results[id]) end
      end
      if state.pendingSell == id then
        state.pendingSell = nil
        if id == state.selected and state.mode == "sell" then actionSell(id, state.results[id]) end
      end
    end
  elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" or event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
    readBrowseResults()
  elseif event == "OWNED_AUCTIONS_UPDATED" then
    pcall(readOwned)
  elseif event == "COMMODITY_PRICE_UPDATED" then
    if state.quote then state.quote.unit, state.quote.total = a1, a2 end
    local a = state.armed
    if a and a.kind == "prof-commodity" then AHAdvisor_ProfPrice(a, a1, a2) end
    if a and a.kind == "buy-commodity" then
      local unit, total = a1, a2
      local it = item(a.itemID)
      local avg = total / math.max(1, a.qty)
      -- cena přišla až po odeslání nákupu = server cenu mezitím změnil a nákup čeká na nové potvrzení
      local during = state.buying and state.buying.itemID == a.itemID
      state.buying = nil
      if avg <= it.buyLimit and total <= AHAdvisor_Spendable() then
        local was = a.ready and a.total or a.est
        a.ready, a.unit, a.total, a.t = true, avg, total, GetTime()
        if during or (was and math.abs(total - was) > math.max(1, was * 0.005)) then
          a.pre = nil
          state.status = string.format("Cena se změnila: %d ks za %s (Ø %s/ks)%s – klikni KUP znovu.",
            a.qty, money(total), money(avg), was and (", čekal jsem " .. money(was)) or "")
        elseif not a.pre then
          state.status = string.format("Cena ověřena: %d ks za %s (Ø %s/ks) – klikni KUP.", a.qty, money(total), money(avg))
        end
      else
        -- dražší než limit / rozpočet: zrušit a hned znovu vyhledat -> nabídne, co jde koupit teď
        pcall(C_AuctionHouse.CancelCommoditiesPurchase)
        state.armed = nil
        state.results[a.itemID] = nil
        if not a.pre or during then
          if state.selected == a.itemID and canQuery() then
            doSearch(a.itemID)
            state.pendingBuy = a.itemID
          end
          state.status = string.format("Cena se změnila (Ø %s > limit %s nebo přes rozpočet) – hledám novou nabídku…",
            money(avg), money(it.buyLimit))
        end
      end
    end
  elseif event == "COMMODITY_PRICE_UNAVAILABLE" then
    state.armed = nil
    state.status = "Cena není k dispozici – zkus znovu."
  elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
    local a = state.buying
    local ar = state.armed
    if not a and ar and (ar.kind == "buy-commodity" or ar.kind == "prof-commodity") and ar.ready then a = ar end
    state.buying = nil
    if a then
      -- materiál na profese = „matbuy“ (nepočítá se do nákupů na přeprodej ani do „dnes utraceno“)
      ledgerAdd((a.prof or a.kind == "prof-commodity") and "matbuy" or "buy", a.itemID, a.qty, a.unit)
      pcall(AHAdvisor_TransitAdd, a.itemID, a.qty)   -- komodita přijde poštou -> plán ji nesmí chtít znovu
      state.results[a.itemID] = nil
      state.status = string.format("Koupeno %d ks za %s.", a.qty, money(a.total))
      local bought = item(a.itemID)
      if bought and bought.listHour == bought.buyHour and a.itemID == state.selected then
        state.mode = "sell"
        state.status = state.status .. string.format(" Teď vystav: Akce (vyhledá), Akce (připraví), Akce (vystaví na %dh).", bought.duration)
      end
    end
    state.armed = nil
  elseif event == "COMMODITY_PURCHASE_FAILED" then
    local id = (state.buying and state.buying.itemID) or (state.armed and state.armed.itemID)
    state.armed = nil
    state.buying = nil
    if id then state.results[id] = nil end
    -- hned znovu vyhledat a připravit novou nabídku (koupí až další klik)
    if id and id == state.selected and canQuery() then
      doSearch(id)
      state.status = "Nekoupilo se (někdo byl rychlejší?) – hledám novou nabídku…"
      state.pendingBuy = id
    else
      state.status = "Nákup selhal (někdo byl rychlejší?) – vyhledej znovu."
    end
  elseif event == "AUCTION_HOUSE_AUCTION_CREATED" then
    -- hra potvrdila vystavení -> teprve teď do deníku (viz actionSell, state.posting)
    local p = state.posting
    if p then
      state.posting = nil
      AHAdvisor_PostConfirmed(p)
      state.status = string.format("Vystaveno %d ks za %s/ks.", p.qty, money(p.price))
    end
  elseif event == "AUCTION_HOUSE_PURCHASE_COMPLETED" then
    AHAdvisor_ConfirmItemBuy(a1)
  elseif event == "AUCTION_CANCELED" then
    if AHAdvisor_ConfirmCancel(a1) then queryOwned() end
  elseif event == "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION" then
    local won = (Enum and Enum.AuctionHouseNotification and Enum.AuctionHouseNotification.AuctionWon) or 2
    if a1 == won and a3 then AHAdvisor_ConfirmItemBuy(a3) end
  elseif event == "BAG_UPDATE_DELAYED" then
    -- pojistka, když server potvrzení nepošle: item je v bagu -> zapsat do deníku
    for i = #(state.itemBuys or {}), 1, -1 do
      local p = state.itemBuys[i]
      if bagScan(p.id) > p.before then
        ledgerAdd(p.kind or "buy", p.id, p.qty, p.unit)
        table.remove(state.itemBuys, i)
        state.status = string.format("Koupeno %d ks %s za %s/ks.", p.qty, itemName(p.id), money(p.unit))
      end
    end
  end
  if state.open then AHAdvisor_Refresh() end
end)

SLASH_AHADVISOR1 = "/aha"
SlashCmdList["AHADVISOR"] = function(msg)
  local sc = msg and msg:match("^scale%s+([%d%.]+)")
  if sc then
    DB.scale = math.max(0.6, math.min(2.0, tonumber(sc)))
    if frame then frame:SetScale(DB.scale) end
    P(string.format("velikost panelu %.2f (uloží se)", DB.scale))
    return
  end
  local rz = msg and msg:match("^rezerva%s+([%d%.]+)")
  if rz then
    DB.reserve = math.floor(tonumber(rz) * 100 + 0.5)   -- v silverech
    reserveCache.t = -10
    P(string.format("rezerva %s – na nákup jde jen to nad ní (uloží se)", money(DB.reserve)))
    if frame then AHAdvisor_Refresh() end
    return
  end
  local mh = msg and msg:match("^vyslo%s+(%d+)")
  if mh then
    DB.minHit = math.max(0, math.min(100, tonumber(mh))) / 100
    state.scroll = 0
    P(string.format("v Nákupu jen itemy s Vyšlo aspoň %d %% (uloží se)", math.floor(DB.minHit * 100 + 0.5)))
    if frame then AHAdvisor_Refresh() end
    return
  end
  if msg == "debug" then
    DB.debug = not DB.debug
    P("ladicí výpis " .. (DB.debug and "ZAPNUT" or "vypnut"))
    return
  end
  if msg == "reset" then
    DB.pos, DB.scale = nil, nil
    if frame and frame:IsShown() then showUI() end
    P("pozice a velikost panelu vráceny na výchozí")
    return
  end
  if msg == "stats" then
    local spent, posted = 0, 0
    for _, e in ipairs(DB.ledger or {}) do
      if e.kind == "buy" then spent = spent + e.qty * e.unit end
      if e.kind == "post" then posted = posted + e.qty * e.unit end
    end
    P(string.format("celkem nakoupeno za %s, vystaveno za %s (prodeje zatím nesleduji).", money(spent), money(posted)))
    return
  end
  local n = 0
  for _ in pairs(DATA.items or {}) do n = n + 1 end
  P(string.format("plán z %s, %d itemů, rozpočet %s. Příkazy: /aha stats, /aha scale 1.3, /aha reset", DATA.generated or "?", n, money(DATA.budget or 0)))
end

-- ===== profese – krok 1 (1.12.): jen ČTENÍ receptů z otevřeného okna profese do SavedVariables =====
-- (DB.prof[jméno profese] = skill, recepty, materiály, výrobek). Nic neklikne, nic nevyrobí. Zkouší
-- moderní rozhraní (C_TradeSkillUI) i klasické (GetTradeSkillInfo) – které má WoW Forever, ukáže DB.prof.
local pc = FH.pc
local function linkID(link) return link and tonumber(link:match("item:(%d+)")) end

-- staré záznamy bez postavy (1.12. dopoledne: DB.prof[profese], pak DB.prof["?"]) smazat – postava je
-- neznámá; recepty se znovu uloží po otevření okna profese na té postavě
function AHAdvisor_ProfMigrate()
  local old = {}
  for k, v in pairs(DB.prof or {}) do
    if k == "?" or (type(v) == "table" and v.recipes) then old[#old + 1] = k end
  end
  for _, k in ipairs(old) do DB.prof[k] = nil end
end

function AHAdvisor_ScanProfession()
  if not DB then return end
  local T = C_TradeSkillUI
  local p = { t = date("%Y-%m-%d %H:%M"), recipes = {},
    api = { modern = (T and T.GetAllRecipeIDs) ~= nil, classic = GetNumTradeSkills ~= nil } }
  local name, rank, maxRank = pc(GetTradeSkillLine)
  if (not name or name == "" or name == "UNKNOWN") and T and T.GetBaseProfessionInfo then
    local info = pc(T.GetBaseProfessionInfo)
    if info then name, rank, maxRank = info.professionName, info.skillLevel, info.maxSkillLevel end
  end
  -- 4.12.: hra občas vrátí prázdné jméno a skill 0/0 -> uložilo se to jako druhá profese „“ (66 receptů
  -- Leatherworking podruhé). Bez jména nic neukládat.
  if name == "" or name == "UNKNOWN" then name = nil end
  p.rank, p.max = rank, maxRank
  local n = 0
  -- moderní: všechny recepty, jen naučené
  if p.api.modern then
    for _, rid in ipairs(pc(T.GetAllRecipeIDs) or {}) do
      local info = pc(T.GetRecipeInfo, rid)
      if info and info.learned then
        local r = { name = info.name, diff = info.relativeDifficulty, reag = {} }
        local sch = pc(T.GetRecipeSchematic, rid, false)
        if sch then
          r.out, r.outMin, r.outMax = sch.outputItemID, sch.quantityMin, sch.quantityMax
          for _, slot in ipairs(sch.reagentSlotSchematics or {}) do
            local rg = slot.reagents and slot.reagents[1]
            if rg and rg.itemID then r.reag[#r.reag + 1] = { id = rg.itemID, q = slot.quantityRequired } end
          end
        end
        p.recipes[#p.recipes + 1] = r
        n = n + 1
        if n >= 500 then break end
      end
    end
  end
  -- klasické: řádky okna profese (jen rozbalené skupiny, bez filtru „mám materiály“)
  if n == 0 and GetNumTradeSkills then
    for i = 1, (pc(GetNumTradeSkills) or 0) do
      local sname, stype, avail = pc(GetTradeSkillInfo, i)
      if sname and stype ~= "header" and stype ~= "subheader" then
        local r = { name = sname, diff = stype, avail = avail, reag = {} }
        r.out = linkID(pc(GetTradeSkillItemLink, i))
        r.outMin, r.outMax = pc(GetTradeSkillNumMade, i)
        for j = 1, (pc(GetTradeSkillNumReagents, i) or 0) do
          local _, _, cnt = pc(GetTradeSkillReagentInfo, i, j)
          r.reag[#r.reag + 1] = { id = linkID(pc(GetTradeSkillReagentItemLink, i, j)), q = cnt }
        end
        p.recipes[#p.recipes + 1] = r
        n = n + 1
        if n >= 500 then break end
      end
    end
  end
  p.n = n
  if not name then return end
  -- každá postava má svoje profese: DB.prof[GUID] = { class, level, profs = { [profese] = … } }
  -- (jen GUID, povolání a level – žádná jména; nakupovat můžeš na jedné postavě pro jinou)
  DB.prof = DB.prof or {}
  AHAdvisor_ProfMigrate()
  local guid = (UnitGUID and pc(UnitGUID, "player")) or "?"
  local ch = DB.prof[guid] or { profs = {} }
  DB.prof[guid] = ch
  local _, classFile = pc(UnitClass, "player")
  ch.class, ch.level, ch.t = classFile or ch.class, pc(UnitLevel, "player") or ch.level, p.t
  local key = name or "?"
  local old = ch.profs[key]
  ch.profs[key] = p
  if not old or old.n ~= n then
    P(string.format("profese %s (%s/%s): uloženo %d receptů – po /reload je uvidím na PC",
      key, tostring(rank or "?"), tostring(maxRank or "?"), n))
  end
end

-- okno profese otevřené / změněné (události TRADE_SKILL_* v EVENTS): přečíst s malým zpožděním, jednou
local profPending = false
function AHAdvisor_ProfEvent()
  if profPending then return end
  profPending = true
  local function run() profPending = false; pcall(AHAdvisor_ScanProfession) end
  if C_Timer and C_Timer.After then C_Timer.After(0.7, run) else run() end
end

-- ===== profese – krok 3 (1.12.): záložka „Profese“ =====
-- Recepty všech postav (DB.prof – přečtené z okna profese), co je na ně potřeba, kolik to stojí na aukci,
-- kolik vynese výrobek a jestli dá skill. KUP materiálu funguje jako Nákup: 1 klik = 1 akce
-- (vyhledat / ověřit cenu / koupit). Nic nevyrábí, nic neběží samo.
-- materiály od obchodníka (na aukci se nekupují; cena = odhad 4× výkupní ceny)
local PROF_VENDOR = {
  [2320] = true, [2321] = true, [4291] = true, [8343] = true, [14341] = true,          -- nitě
  [2678] = true, [2692] = true, [3713] = true, [159] = true, [30817] = true, [4289] = true, -- koření, voda, mouka, sůl
  [2324] = true, [2604] = true, [2605] = true, [6260] = true, [4340] = true, [4341] = true, [4342] = true, -- barvy
  [3371] = true, [3372] = true, [8925] = true, [18256] = true,                          -- lahvičky
  [6217] = true, [4399] = true, [4400] = true, [2880] = true, [3466] = true, [4470] = true, -- tyč, pažby, flux, dřevo
}
-- obchodníci z databáze Questie (itemKeys.vendors): kdo item prodává, jen přátelští k tvé frakci; bez návštěvy.
-- Vrací seznam { id, name, here } (here = má spawn v zóně, kde stojíš), prázdný = nikdo / Questie není.
AHAdvisor_QVCache = {}
function AHAdvisor_QuestieVendors(id)
  if not id then return {} end
  local c = AHAdvisor_QVCache[id]
  if c then return c end
  local out = {}
  -- 4.12.: přednostně vlastní data (QAData.iv / vn z extract_questie.py) – Questie pak není potřeba
  local QA = _G.QAData
  if QA and QA.iv and QA.vn then
    local myMap = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
    local fac = UnitFactionGroup and UnitFactionGroup("player")
    fac = fac == "Horde" and "H" or fac == "Alliance" and "A" or nil
    for _, npc in ipairs(QA.iv[id] or {}) do
      local v = QA.vn[npc]
      if v and (not v.fr or not fac or v.fr:find(fac, 1, true)) then
        local here = false
        for _, m in ipairs(v.m or {}) do if myMap and m == myMap then here = true end end
        out[#out + 1] = { id = npc, name = v.n, here = here }
      end
    end
    -- (bez cache: „tady“ se mění s zónou a průchod je levný)
    table.sort(out, function(a, b) return (a.here and 1 or 0) > (b.here and 1 or 0) end)
    return out
  end
  local QDB = QuestieLoader and QuestieLoader.ImportModule and QuestieLoader:ImportModule("QuestieDB")
  if QDB and QDB.QueryItemSingle and QDB.QueryNPCSingle then
    local ok, npcs = pcall(QDB.QueryItemSingle, id, "vendors")
    local ZDB = QuestieLoader:ImportModule("ZoneDB")
    local myMap = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
    for _, npc in ipairs((ok and type(npcs) == "table") and npcs or {}) do
      local okF, fr = pcall(QDB.QueryNPCSingle, npc, "friendlyToFaction")
      local friendly = true
      if okF and QDB.IsFriendlyToPlayer then
        local okP, v = pcall(QDB.IsFriendlyToPlayer, fr)
        friendly = not okP or v
      end
      if friendly then
        local _, name = pcall(QDB.QueryNPCSingle, npc, "name")
        local _, spawns = pcall(QDB.QueryNPCSingle, npc, "spawns")
        local here = false
        for area in pairs(type(spawns) == "table" and spawns or {}) do
          local okZ, ui = pcall(function() return ZDB and ZDB:GetUiMapIdByAreaId(area) end)
          if okZ and myMap and ui == myMap then here = true end
        end
        out[#out + 1] = { id = npc, name = type(name) == "string" and name or nil, here = here }
      end
    end
    table.sort(out, function(a, b) return (a.here and 1 or 0) > (b.here and 1 or 0) end)
    AHAdvisor_QVCache[id] = out   -- jen když Questie odpověděl (jinak zkusit znovu později)
  end
  return out
end

-- materiál od obchodníka: pevný seznam výše + co addon viděl u obchodníka (DB.vendor, AHAdvisor_VendorScan, 3.12.)
-- + běžné zboží podle počtu obchodníků (FH.VendorCommon, data z QuestieDB). 3.12.: dřív stačil 1 obchodník
-- v Questie -> Medium/Heavy Leather („prodává“ Lhara na Darkmoon Faire, náhodně pár kusů) a Kingsblood
-- (pár obchodníků s omezenou zásobou) se hlásily jako „obchod“ s odhadnutou cenou a nešly do aukce
function AHAdvisor_IsVendorMat(id)
  if not id then return false end
  if state.ahPick and state.ahPick[id] then return false end   -- chceš to z aukce (klik na „U obchodníka“)
  if PROF_VENDOR[id] or (DB and DB.vendor and DB.vendor[id]) then return true end
  if AHAdvisor_VendorRefuted(id) then return false end   -- byl jsi tam a nemá to (3.12.)
  local common = FH.VendorCommon(id)
  if common ~= nil then return common end
  return #AHAdvisor_QuestieVendors(id) >= FH.VENDOR_COMMON   -- bez dat questů: Questie, stejná hranice
end

-- kde koupit: obchodník, u kterého jsi to viděl, jinak první z Questie (přednost má tvoje zóna)
function AHAdvisor_VendorWhere(id)
  local seen = DB and DB.vendor and DB.vendor[id]
  if seen and seen.npc then return seen.npc end
  -- první obchodník z databáze, u kterého jsi nezjistil, že to nemá
  local no = DB and DB.vendNo and DB.vendNo[id]
  for _, q in ipairs(AHAdvisor_QuestieVendors(id)) do
    if q.name and not (no and no[q.name]) then return q.name end
  end
  return nil
end
local PROF_ABBR = { Leatherworking = "LW", Cooking = "Cook", ["First Aid"] = "FA", Skinning = "Skin",
  Tailoring = "Tail", Blacksmithing = "BS", Engineering = "Eng", Alchemy = "Alch", Enchanting = "Ench",
  Mining = "Mine", Jewelcrafting = "JC", Inscription = "Insc", Fishing = "Fish", Herbalism = "Herb" }
-- obtížnost receptu = šance na +1 skill (oranžová / žlutá / zelená / šedá)
local PROF_DIFF = { optimal = { 1, "|cffff8040jistě|r" }, medium = { 2, "|cffffff00často|r" },
  easy = { 3, "|cff40c040občas|r" }, trivial = { 4, "|cff808080nic|r" } }
local PROF_DIFF_NUM = { [0] = "optimal", [1] = "medium", [2] = "easy", [3] = "trivial" }
local PROF_COLS = {
  -- vpravo v hlavičce (od x 942) jsou šipky posouvání -> sloupce končí před nimi, tlačítko KUP je jen v řádcích
  { key = "name",   label = "Recept",            x = 42,  w = 218, justify = "LEFT",   sort = "name" },
  { key = "skill",  label = "Skill",             x = 264, w = 70,  justify = "CENTER", sort = "skill" },
  -- 2.12.: „Mám/třeba“ + „Stav“ sloučené – jen co chybí (2 řádky), dřív useknuté „0/60 Light Leather, 0/40…“
  { key = "who",    label = "Materiál",          x = 338, w = 244, justify = "LEFT" },
  { key = "cost",   label = "Mat./ks",           x = 586, w = 80,  justify = "RIGHT",  sort = "cost" },
  { key = "value",  label = "Výrobek",           x = 670, w = 80,  justify = "RIGHT" },
  { key = "profit", label = "Zisk/ks",           x = 754, w = 80,  justify = "RIGHT",  sort = "profit" },
}
local PROF_QTY = { 1, 3, 5, 10, 20 }   -- přepínač „Kolikrát“ vpravo dole (2.12.: přidáno 3×)
local profUI = { rows = {}, head = {} }

local function profDiff(d)
  if type(d) == "number" then d = PROF_DIFF_NUM[d] end
  return PROF_DIFF[d] or { 5, "|cff888888?|r" }
end

local function profMe() return (UnitGUID and pc(UnitGUID, "player")) or nil end

-- volby záložky (pamatují se): postava (GUID / „all“), profese (nil = vše), kolikrát vyrobit, řazení
function AHAdvisor_ProfState()
  if DB.prof then AHAdvisor_ProfMigrate() end   -- staré záznamy bez postavy pryč
  -- profese bez jména (chybné čtení okna profese, 4.12.) pryč
  for _, ch in pairs(DB.prof or {}) do
    if ch.profs then ch.profs[""] = nil; ch.profs["?"] = nil end
  end
  DB.profUI = DB.profUI or {}
  local u = DB.profUI
  u.qty = u.qty or 1
  u.sort = u.sort or "profit"
  if u.char ~= "all" and not (DB.prof and DB.prof[u.char or ""]) then
    local me = profMe()
    u.char = (me and DB.prof and DB.prof[me]) and me or "all"
  end
  -- vybraná profese (rozcestník -> recepty jedné profese jedné postavy): "GUID|profese", nil = rozcestník
  if u.pick then
    local g, pn = u.pick:match("^(.-)|(.+)$")
    -- „<profese> – za Favor“ / „<profese> – můj boost“ = pohledy té profese
    pn = pn and (AHAdvisor_FavorBase(pn) or AHAdvisor_BoostBase(pn) or pn)
    local ch = g and DB.prof and DB.prof[g]
    if not (ch and ch.profs and ch.profs[pn]) then u.pick = nil end
  end
  u.prof = nil   -- starý filtr (před rozcestníkem)
  return u
end

-- rozcestník: klik na profesi -> jen její recepty; nil = zpět na rozcestník
function AHAdvisor_ProfPick(pick)
  local u = AHAdvisor_ProfState()
  u.pick = pick
  if pick then state.profFocus = pick end   -- po „< Zpět“ zůstane zvýrazněná profese, ze které jsi přišel
  state.profScroll, state.profSel = 0, nil
  if state.armed and state.armed.kind == "prof-commodity" then
    pcall(C_AuctionHouse.CancelCommoditiesPurchase); state.armed = nil
  end
  state.status = ""
  AHAdvisor_Refresh()
end

-- postavy s recepty: tahle první
function AHAdvisor_ProfChars()
  local me = profMe()
  local out = {}
  for guid, ch in pairs((DB and DB.prof) or {}) do
    if type(ch) == "table" and ch.profs then out[#out + 1] = guid end
  end
  table.sort(out, function(a, b)
    if a == me then return true end
    if b == me then return false end
    return a < b
  end)
  return out, me
end

-- popisek postavy bez jména (ukládá se jen GUID, povolání, level)
function AHAdvisor_ProfCharLabel(guid, short)
  local ch = DB.prof and DB.prof[guid]
  if not ch then return "?" end
  local cls = ch.class and ((LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[ch.class])
    or (ch.class:sub(1, 1) .. ch.class:sub(2):lower())) or "postava"
  return cls .. " " .. tostring(ch.level or "?") .. ((not short and guid == profMe()) and " (ty)" or "")
end

function AHAdvisor_ProfItemName(id)
  if not id then return "?" end
  local it = item(id)
  if it and it.name and not it.name:find("^item %d+$") then return it.name end
  local n = C_Item and C_Item.GetItemNameByID and pc(C_Item.GetItemNameByID, id)
  if type(n) ~= "string" or n == "" then n = GetItemInfo and pc(GetItemInfo, id) end
  if type(n) == "string" and n ~= "" then return n end
  AHAdvisor_ProfVendorSell(id)   -- vyžádá item od hry; jméno se doplní po překreslení
  return "item " .. id
end

-- kolik dá obchodník za kus (11. hodnota GetItemInfo); nil = nevím / nic
function AHAdvisor_ProfVendorSell(id)
  if not GetItemInfo or not id then return nil end
  local r = { pcall(GetItemInfo, id) }
  if r[1] and r[2] == nil then
    -- hra item ještě nemá v cache (1.12.: „?“ u Light Armor Kit, i když tooltip cenu znal) -> vyžádat jednou,
    -- po GET_ITEM_INFO_RECEIVED se tabulka překreslí
    state.profReq = state.profReq or {}
    if not state.profReq[id] then
      state.profReq[id] = true
      if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    end
  end
  local v = r[1] and r[12]
  return (type(v) == "number" and v > 0) and v or nil
end

-- dorazily informace o itemu: v záložce Profese překreslit (nejvýš jednou za 0,5 s)
local profInfoPending = false
function AHAdvisor_ProfInfoEvent()
  if profInfoPending or not state.open or state.tab ~= "prof" then return end
  profInfoPending = true
  local function run() profInfoPending = false; if state.open and state.tab == "prof" then AHAdvisor_Refresh() end end
  if C_Timer and C_Timer.After then C_Timer.After(0.5, run) else run() end
end

-- cena materiálu za kus: od obchodníka odhad, jinak nejlevnější cizí nabídka na aukci (nil = nikdo / nevím)
function AHAdvisor_ProfMatUnit(id)
  local m = state.market[id]
  local seen = DB and DB.vendor and DB.vendor[id]
  if seen and seen.p then return seen.p, "vendor" end   -- přesná cena, jak ji obchodník prodával
  if AHAdvisor_IsVendorMat(id) then
    -- odhad: obchodník prodává za ~4× výkupní cenu (tu hra zná u každého itemu); přesná po první návštěvě
    local v = AHAdvisor_ProfVendorSell(id)
    if v then return v * 4, "vendor" end
    -- 2.12.: hra u nití / soli výkupní cenu nevrací -> celý recept měl „?“ (Mat./ks, Zisk/ks). Odhad:
    -- nejlevnější nabídka na aukci, jinak obvyklá cena z PC (Data.lua sell / mk); obchodník bývá levnější
    local it, mk = item(id), DATA.mk and DATA.mk[id]
    local est = (m and m.min) or (it and (it.sellTarget or 0) > 0 and it.sellTarget) or (mk and mk[1])
    return est, "vendor"
  end
  if m and m.min then return m.min, "ah" end
  return nil, m and "none" or "unknown"
end

-- obsah bagů tahle postavy: [itemID] = kusů
local function profBag()
  local c = {}
  AHAdvisor_BagDiag()
  for bag = 0, lastBag() do
    local n = numSlots(bag)
    for slot = 1, (type(n) == "number" and n or 0) do
      local id = slotItemID(bag, slot)
      if id then c[id] = (c[id] or 0) + (slotCount(bag, slot) or 0) end
    end
  end
  return c
end

-- kolik kusů má tahle postava v bance (3.12.: nákup plánu jiné postavy – co máš v bance, nekupuj znovu).
-- Hra zná obsah banky i mimo bankéře (GetItemCount s bankou); jinak to, co si Pošta zapamatovala u bankéře.
-- počet kusů (bagy, s bank = i banka): 4.12. klient Forever nemá starou GetItemCount, jen C_Item.GetItemCount
-- (u obchodníka proto recept v bagu „neviděl“ a nabídl ho koupit znovu)
function AHAdvisor_ItemCount(id, bank)
  local n = pc(GetItemCount, id, bank and true or false)
  if type(n) ~= "number" and C_Item then n = pc(C_Item.GetItemCount, id, bank and true or false) end
  return type(n) == "number" and n or nil
end

function AHAdvisor_BankCount(id)
  local all = AHAdvisor_ItemCount(id, true)
  local bags = AHAdvisor_ItemCount(id, false)
  if type(all) == "number" and type(bags) == "number" and all > bags then return all - bags end
  local m = FHMailDB and FHMailDB.chars and FHMailDB.chars[profMe() or ""]
  return (m and m.bank and m.bank[id]) or 0
end

-- jeden recept na n× výroby: materiály (potřeba / v bagu / chybí), náklady, hodnota výrobku, zisk
function AHAdvisor_ProfCalc(r, bag, n)
  local cut = DATA.cut or 0.05
  local cost, known, mats = 0, true, {}
  local buyN, buyCost, buyKnown, vendorMiss, craftable = 0, 0, true, 0, nil
  for _, g in ipairs(r.reag or {}) do
    if g.id then
      local q = g.q or 1
      local unit, src = AHAdvisor_ProfMatUnit(g.id)
      local have = bag[g.id] or 0
      local need = q * n
      local miss = math.max(0, need - have)
      craftable = math.min(craftable or math.huge, math.floor(have / q))
      if unit then cost = cost + unit * q else known = false end
      if miss > 0 then
        if AHAdvisor_IsVendorMat(g.id) then
          vendorMiss = vendorMiss + 1
        else
          buyN = buyN + 1
          if unit then buyCost = buyCost + unit * miss else buyKnown = false end
        end
      end
      mats[#mats + 1] = { id = g.id, q = q, need = need, have = have, miss = miss, unit = unit, src = src,
                          vendor = AHAdvisor_IsVendorMat(g.id) }
    end
  end
  local outN = ((r.outMin or 1) + (r.outMax or r.outMin or 1)) / 2
  local value, vsrc, ahUnit, vendUnit
  if r.out then
    local m = state.market[r.out]
    ahUnit = m and m.min
    vendUnit = AHAdvisor_ProfVendorSell(r.out)
    local ah = ahUnit and ahUnit * (1 - cut)
    if ah and (not vendUnit or ah >= vendUnit) then value, vsrc = ah * outN, "ah"
    elseif vendUnit then value, vsrc = vendUnit * outN, "vendor" end
  end
  return { cost = known and cost or nil, value = value, vsrc = vsrc, ahUnit = ahUnit, vendUnit = vendUnit,
           profit = (known and value) and (value - cost) or nil, mats = mats, craftable = craftable or 0,
           buyN = buyN, buyCost = buyCost, buyKnown = buyKnown, vendorMiss = vendorMiss, outN = outN }
end

-- řádky tabulky podle voleb (postava, profese, n×, řazení)
function AHAdvisor_ProfList()
  local u = AHAdvisor_ProfState()
  -- 4.12.: recepty za Favor = vlastní pohled (řádek „<profese> – za Favor“ v rozcestníku), nemíchají se s naučenými
  if u.pick then
    local g, pn = u.pick:match("^(.-)|(.+)$")
    local bb = pn and AHAdvisor_BoostBase(pn)
    if bb then return AHAdvisor_BoostRows(u, g, bb) end
    local base = pn and AHAdvisor_FavorBase(pn)
    if base then
      local ch = DB.prof[g]
      local rows = AHAdvisor_FavorRows(g, base, ch and ch.profs and ch.profs[base])
      -- „Pro tebe“: vylepšení nahoru (od největšího), pak ostatní podle skillu; přepínač „jen vylepšení“
      local w = AHAdvisor_GearFor(g)
      local lvl = w and DB.gear[w].level or 0
      local out, bestOf = {}, {}
      for _, c in ipairs(rows) do
        c.up = w and AHAdvisor_GearUpgrade(c.fr.out, w) or nil
        c.gain = (c.up and not c.up.cant and c.up.delta > 0.05) and c.up.pct or nil
        local mode = u.favUp
        if mode == true then mode = "all" end   -- starší uložená volba
        -- „boost“ (4.12.): jen co jde obléct teď / do AHAdvisor_GEAR_AHEAD levelů a z každého slotu to nejlepší
        local near = c.gain and (c.up.lvl or 0) <= lvl + AHAdvisor_GEAR_AHEAD
        if not mode then
          out[#out + 1] = c
        elseif mode == "all" and c.gain then
          out[#out + 1] = c
        elseif mode == "boost" and near then
          local sk = AHAdvisor_GEAR_SLOTNAME[c.up.slot] or c.up.slot
          local b = bestOf[sk]
          if not b or c.gain > b.gain then bestOf[sk] = c end
        end
      end
      if u.favUp == "boost" then for _, c in pairs(bestOf) do out[#out + 1] = c end end
      table.sort(out, function(a, b)
        if (a.gain ~= nil) ~= (b.gain ~= nil) then return a.gain ~= nil end
        if a.gain and a.gain ~= b.gain then return a.gain > b.gain end
        if a.fr.skill ~= b.fr.skill then return a.fr.skill < b.fr.skill end
        return a.fr.name < b.fr.name
      end)
      return out
    end
  end
  local bag = profBag()
  local list = {}
  local chars, me = AHAdvisor_ProfChars()
  local cidx = {}
  for i, g in ipairs(chars) do cidx[g] = i end
  for _, guid in ipairs(chars) do
    if u.pick or u.char == "all" or u.char == guid then
      for pname, p in pairs(DB.prof[guid].profs or {}) do
        local pick = guid .. "|" .. pname
        if not u.pick or u.pick == pick then
          local menu = { menu = true, pick = pick, guid = guid, pname = pname, p = p, n = 0, nProfit = 0, nSkill = 0 }
          for i, r in ipairs(p.recipes or {}) do
            -- r.fixed: nákup z plánu modulu Profese (množství celkem, ne × Kolikrát); nakupuje jiná postava
            -- (3.12.) -> má se = co měla v bagu postava s profesí při odeslání (g.own) + co máš ty
            local b = bag
            if r.fixed then
              -- plán: + co mi jde poštou (koupené, ještě nevybrané); jiná postava navíc banka a bag majitele
              b = setmetatable({}, { __index = bag })
              for _, g in ipairs(r.reag or {}) do
                if g.id then
                  b[g.id] = (bag[g.id] or 0) + AHAdvisor_Transit(me, g.id)
                    + (guid ~= me and ((g.own or 0) + AHAdvisor_BankCount(g.id)) or 0)
                end
              end
            end
            local c = AHAdvisor_ProfCalc(r, b, r.fixed and 1 or u.qty)
            c.r, c.guid, c.pname, c.p, c.key = r, guid, pname, p, pick .. "|" .. i
            c.diff = profDiff(r.diff)
            -- 4.12.: vylepšení výbavy („Pro tebe“) jen v otevřené profesi (rozcestník to nepotřebuje)
            if u.pick and r.out and not r.fixed then
              local w = AHAdvisor_GearFor(guid)
              c.up = w and AHAdvisor_GearUpgrade(r.out, w) or nil
            end
            menu.n = menu.n + 1
            if c.profit and c.profit > 0 then menu.nProfit = menu.nProfit + 1 end
            if c.diff[1] <= 3 then menu.nSkill = menu.nSkill + 1 end
            if u.pick then list[#list + 1] = c end
          end
          if not u.pick then
            list[#list + 1] = menu
            -- pod profesí řádek „recepty za Favor“ (jen skutečná profese, ne plán), když nějaké neumí
            local fm = AHAdvisor_FavorMenu(guid, pname, p)
            if fm then list[#list + 1] = fm end
            local bm = AHAdvisor_BoostMenu(guid, pname, p)
            if bm then list[#list + 1] = bm end
          end
        end
      end
    end
  end
  -- rozcestník: postava (hlavička; tahle první) a pod ní její profese podle abecedy
  if not u.pick then
    -- 4.12.: seznam „chci vyrobit“ z okna Profese (<prof> -> výroba) hned pod jménem postavy – v abecedě
    -- byl až pod plány a na Decku (8 řádků) mimo obrazovku
    local function top(m) return (type(m.pname) == "string" and m.pname:find(" %-> výroba$")) and 0 or 1 end
    table.sort(list, function(a, b)
      if a.guid ~= b.guid then return cidx[a.guid] < cidx[b.guid] end
      if top(a) ~= top(b) then return top(a) < top(b) end
      return a.pname < b.pname
    end)
    local out, last = {}, nil
    for _, m in ipairs(list) do
      if m.guid ~= last then
        last = m.guid
        local t
        for _, p in pairs(DB.prof[m.guid].profs or {}) do if p.t and (not t or p.t > t) then t = p.t end end
        out[#out + 1] = { charhead = true, guid = m.guid, t = t }
      end
      out[#out + 1] = m
    end
    return out
  end
  local s = u.sort
  table.sort(list, function(a, b)
    if s == "skill" and a.diff[1] ~= b.diff[1] then return a.diff[1] < b.diff[1] end
    if s == "name" and a.r.name ~= b.r.name then return (a.r.name or "") < (b.r.name or "") end
    if s == "cost" and a.cost ~= b.cost then return (a.cost or math.huge) < (b.cost or math.huge) end
    local pa, pb = a.profit or -math.huge, b.profit or -math.huge
    if pa ~= pb then return pa > pb end
    return a.key < b.key
  end)
  -- 3.12.: nákup na plán rozepsat pod sebe po materiálech – každý řádek má vlastní KUP. Řádek materiálu je
  -- „recept“ s jediným materiálem (c.mats = { m }), takže KUP, detail i graf fungují beze změny.
  local out = {}
  for _, c in ipairs(list) do
    out[#out + 1] = c
    if c.r.fixed then
      local ms = {}
      for _, m in ipairs(c.mats) do ms[#ms + 1] = m end
      table.sort(ms, function(a, b)
        if (a.miss > 0) ~= (b.miss > 0) then return a.miss > 0 end
        if a.vendor ~= b.vendor then return not a.vendor end
        return (a.unit or 0) * a.miss > (b.unit or 0) * b.miss
      end)
      for _, m in ipairs(ms) do
        local s = setmetatable({}, { __index = c })
        local ah = m.miss > 0 and not m.vendor
        s.matrow, s.m, s.mats, s.key = true, m, { m }, c.key .. "|m" .. m.id
        s.buyN = ah and 1 or 0
        s.buyCost = (ah and m.unit) and m.unit * m.miss or 0
        s.buyKnown = (not ah) or m.unit ~= nil
        s.vendorMiss = (m.miss > 0 and m.vendor) and 1 or 0
        s.craftable = math.floor(m.have / math.max(1, m.q or 1))
        out[#out + 1] = s
      end
    end
  end
  return out
end

-- ===== Výbava (4.12.): o kolik by vyrobený item vylepšil výbavu postavy („Pro tebe“ u receptů) =====
-- Jako hodnota v OneForAll (UI/GearValue.lua): statistiky itemu × váhy specu (DATA.gear z PC: SimGear Forever +
-- úpravy OneForAll; pod 60 křivka podle levelu, bez talentů obecná „Leveling“), ratingy převedené na %. Porovnává
-- se s tím, co má postava v tom slotu (prsteny / trinkety: slabší z obou, obouručka: hlavní + druhá ruka); % je
-- z hodnoty celé výbavy. Výbava se čte na každé postavě při přihlášení / změně (DB.gear[GUID]), spec: DB.gearSpec
-- (tlačítko „Hodnotit pro“), jinak strom s nejvíc body (pokud ho klient prozradí), jinak obecný.
AHAdvisor_GEAR_SLOTS = { 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 }   -- bez košile a tabardu
AHAdvisor_GEAR_LOC = { INVTYPE_HEAD = { 1 }, INVTYPE_NECK = { 2 }, INVTYPE_SHOULDER = { 3 }, INVTYPE_CHEST = { 5 },
  INVTYPE_ROBE = { 5 }, INVTYPE_WAIST = { 6 }, INVTYPE_LEGS = { 7 }, INVTYPE_FEET = { 8 }, INVTYPE_WRIST = { 9 },
  INVTYPE_HAND = { 10 }, INVTYPE_FINGER = { 11, 12 }, INVTYPE_TRINKET = { 13, 14 }, INVTYPE_CLOAK = { 15 },
  INVTYPE_WEAPON = { 16, 17 }, INVTYPE_2HWEAPON = { 16 }, INVTYPE_WEAPONMAINHAND = { 16 }, INVTYPE_WEAPONOFFHAND = { 17 },
  INVTYPE_SHIELD = { 17 }, INVTYPE_HOLDABLE = { 17 }, INVTYPE_RANGED = { 18 }, INVTYPE_RANGEDRIGHT = { 18 },
  INVTYPE_THROWN = { 18 }, INVTYPE_RELIC = { 18 } }
AHAdvisor_GEAR_SLOTNAME = { [1] = "hlava", [2] = "krk", [3] = "ramena", [5] = "hruď", [6] = "pás", [7] = "nohy",
  [8] = "boty", [9] = "zápěstí", [10] = "ruce", [11] = "prsten", [12] = "prsten", [13] = "trinket", [14] = "trinket",
  [15] = "plášť", [16] = "zbraň", [17] = "druhá ruka", [18] = "na dálku" }
-- co třída unese (Forever = klasická pravidla, převzato z OneForAll UI/GearPlanner.lua): zbroj 1 látka 2 kůže
-- 3 kroužky 4 plát (kroužky / plát až od 40), štít, relikvie, podtřídy zbraní
AHAdvisor_GEAR_ARMOR = { WARRIOR = 4, PALADIN = 4, HUNTER = 3, SHAMAN = 3, ROGUE = 2, DRUID = 2, PRIEST = 1, MAGE = 1, WARLOCK = 1 }
AHAdvisor_GEAR_SHIELD = { WARRIOR = true, PALADIN = true, SHAMAN = true }
AHAdvisor_GEAR_RELIC = { PALADIN = 7, DRUID = 8, SHAMAN = 9 }
AHAdvisor_GEAR_DUAL = { WARRIOR = true, ROGUE = true, HUNTER = true }
AHAdvisor_GEAR_WEAPONS = {
  WARRIOR = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 13, 15, 16, 18 }, PALADIN = { 0, 1, 4, 5, 6, 7, 8 },
  HUNTER = { 0, 1, 2, 3, 6, 7, 8, 10, 13, 15, 16, 18 }, ROGUE = { 0, 2, 3, 4, 7, 13, 15, 16, 18 },
  PRIEST = { 4, 10, 15, 19 }, SHAMAN = { 0, 1, 4, 5, 10, 13, 15 }, MAGE = { 7, 10, 15, 19 }, WARLOCK = { 7, 10, 15, 19 },
  DRUID = { 4, 5, 6, 10, 13, 15 },
}
AHAdvisor_GearGen = 0   -- roste při každém novém čtení výbavy (zahodí spočítané hodnoty)
-- filtr „Můj boost“: item jde obléct nejvýš o tolik levelů později (4.12. odpoledne 5 -> 0: „omezení na můj
-- level“ – plášť od lvl 25 na levelu 22 nechtěl)
AHAdvisor_GEAR_AHEAD = 0
function AHAdvisor_GearAheadText()
  return AHAdvisor_GEAR_AHEAD > 0 and ("do +" .. AHAdvisor_GEAR_AHEAD .. " lvl") or "na tvůj level"
end

-- statistiky itemu (odkaz / "item:ID") jen se známými klíči; nil = klient je ještě nemá
function AHAdvisor_GearStatsOf(link)
  local f = (C_Item and C_Item.GetItemStats) or GetItemStats
  if not (f and DATA.gear) then return nil end
  local s = pc(f, link)
  if type(s) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(s) do if DATA.gear.keys[k] and type(v) == "number" then out[k] = v end end
  return out
end

-- strom talentů s nejvíc body (1–3) – klasické API (jméno, ikona, body) i novější (id, jméno, popis, ikona, body)
function AHAdvisor_GearAutoSpec()
  if not GetTalentTabInfo then return nil end
  local best, tree = 0, nil
  for i = 1, 3 do
    local r = { pcall(GetTalentTabInfo, i) }
    if r[1] then
      local pts
      if type(r[2]) == "string" and type(r[4]) == "number" then pts = r[4]
      elseif type(r[6]) == "number" then pts = r[6] end
      if pts and pts > best then best, tree = pts, i end
    end
  end
  return tree
end

-- přečíst výbavu přihlášené postavy (bez enchantů, jako OneForAll); co klient ještě nezná, zkusí znovu
function AHAdvisor_GearScan()
  local g = profMe()
  if not (DB and g and GetInventoryItemLink and DATA.gear) then return end
  local _, cls = pc(UnitClass, "player")
  local slots, missing = {}, 0
  for _, s in ipairs(AHAdvisor_GEAR_SLOTS) do
    local link = pc(GetInventoryItemLink, "player", s)
    if type(link) == "string" then
      link = (link:gsub("(item:%d+):%d*", "%1:0", 1))
      local st = AHAdvisor_GearStatsOf(link)
      slots[s] = { id = tonumber(link:match("item:(%d+)")), st = st }
      if not st then missing = missing + 1 end
    end
  end
  DB.gear = DB.gear or {}
  local old = DB.gear[g] or {}
  DB.gear[g] = { class = cls or old.class, level = pc(UnitLevel, "player") or old.level, slots = slots,
                 spec = AHAdvisor_GearAutoSpec() or old.spec, t = date("%Y-%m-%d %H:%M") }
  AHAdvisor_GearGen = AHAdvisor_GearGen + 1
  state.gearTries = missing > 0 and (state.gearTries or 0) + 1 or 0
  if missing > 0 and state.gearTries <= 5 and C_Timer and C_Timer.After then
    C_Timer.After(3, function() pcall(AHAdvisor_GearScan) end)
  end
end

-- váhy pro třídu, level a spec (index do specs; nil = obecné „Leveling“)
function AHAdvisor_GearWeights(cls, level, spec)
  local data = DATA.gear and DATA.gear.classes and DATA.gear.classes[cls]
  if not data then return nil end
  level = level or 1
  local key = cls .. "|" .. level .. "|" .. tostring(spec)
  state.gearW = state.gearW or {}
  if state.gearW[key] then return state.gearW[key] end
  local sp = spec and data.specs and data.specs[spec]
  local w = {}
  if sp and level >= 60 then
    for k, v in pairs(sp.raid or {}) do w[k] = v end
  else
    local curve = (data.curves or {})[sp and sp.curve or "Leveling"] or (data.curves or {}).Leveling
    if not (curve and curve[1]) then return nil end
    local a, b = curve[1], curve[#curve]
    if level <= a[1] then b = a
    elseif level >= b[1] then a = b
    else
      for i = 1, #curve - 1 do
        if level >= curve[i][1] and level <= curve[i + 1][1] then a, b = curve[i], curve[i + 1]; break end
      end
    end
    local t = (b[1] > a[1]) and ((level - a[1]) / (b[1] - a[1])) or 0
    for k, v in pairs(a[2]) do w[k] = v end
    for k in pairs(b[2]) do w[k] = w[k] or 0 end
    for k, va in pairs(w) do w[k] = va + ((b[2][k] or 0) - va) * t end
  end
  -- Forever má jeden hit a jeden crit pro boj i kouzla
  w.hit = math.max(w.hit or 0, w.shit or 0); w.crit = math.max(w.crit or 0, w.scrit or 0)
  state.gearW[key] = w
  return w
end

function AHAdvisor_GearScore(st, w, slot)
  local keys, rating = DATA.gear.keys, DATA.gear.rating or {}
  local total = 0
  for k, v in pairs(st or {}) do
    local s = keys[k]
    if s then
      local wk = s
      if s == "dps" then
        wk = (slot == 17 and w.dpsoh and "dpsoh") or ((slot == 16 or slot == 17) and w.dpsmelee and "dpsmelee")
          or (slot == 18 and w.dpsranged and "dpsranged") or "dps"
      end
      local wt = w[wk] or 0
      if s == "hit" or s == "shit" then wt = w.hit elseif s == "crit" or s == "scrit" then wt = w.crit end
      if k == "ITEM_MOD_SPELL_POWER_SHORT" then wt = math.max(wt, w.heal or 0) end   -- léčí i poškozuje: vyšší
      if wt > 0 then total = total + (rating[s] and v / rating[s] or v) * wt end
    end
  end
  return total
end

-- vyráběný item: kam se obléká, typ, level na nošení, statistiky; false = nedá se obléct, nil = data se načítají.
-- link (tooltip): statistiky podle odkazu – náhodné „of the Eagle“ má jiné než samotné ID (enchant se nepočítá)
function AHAdvisor_GearItem(id, link)
  state.gearItem = state.gearItem or {}
  link = type(link) == "string" and (link:gsub("(item:%d+):%d*", "%1:0", 1)) or nil
  local key = link and link:match("(item:[%-%d:]+)") or id
  local c = state.gearItem[key]
  if c ~= nil then return c end
  local inst = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
  local _, _, _, loc, _, cid, sub = pc(inst, id)
  if type(loc) ~= "string" then return nil end
  if not AHAdvisor_GEAR_LOC[loc] then state.gearItem[key] = false; return false end
  local name, _, _, _, minLvl = GetItemInfo(id)
  local st = name and AHAdvisor_GearStatsOf(link or ("item:" .. id))
  if not st then
    if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    return nil
  end
  c = { loc = loc, cid = cid, sub = sub, lvl = tonumber(minLvl) or 0, st = st }
  state.gearItem[key] = c
  return c
end

function AHAdvisor_GearUsable(cls, level, c)
  if c.cid == 2 then
    for _, s in ipairs(AHAdvisor_GEAR_WEAPONS[cls] or {}) do if s == c.sub then return true end end
    return false
  end
  if c.cid ~= 4 or c.loc == "INVTYPE_CLOAK" or c.sub == 0 then return true end
  if c.sub == 6 then return AHAdvisor_GEAR_SHIELD[cls] or false end
  if c.sub >= 7 and c.sub <= 9 then return AHAdvisor_GEAR_RELIC[cls] == c.sub end
  local max = AHAdvisor_GEAR_ARMOR[cls] or 1
  if max >= 3 and (level or 60) < 40 then max = max - 1 end
  return c.sub <= max
end

-- pro koho se hodnotí výrobky postavy crafter: zvolená (tlačítko), jinak ona sama, jinak přihlášená
function AHAdvisor_GearFor(crafter)
  local g = DB.gearFor and DB.gearFor[crafter]
  if g and DB.gear and DB.gear[g] then return g end
  if crafter and DB.gear and DB.gear[crafter] then return crafter end
  local me = profMe()
  if me and DB.gear and DB.gear[me] then return me end
end

function AHAdvisor_GearSpecOf(guid)
  local gd = DB.gear and DB.gear[guid]
  return (DB.gearSpec and DB.gearSpec[guid]) or (gd and gd.spec)
end

-- třída postavy: z uložené výbavy, u přihlášené i ze hry (výbava ještě nemusí být přečtená)
function AHAdvisor_GearClass(guid)
  local gd = DB.gear and DB.gear[guid]
  if gd and gd.class then return gd.class end
  if guid and guid == profMe() then local _, cls = pc(UnitClass, "player"); return cls end
end

-- Nastavení: další spec třídy postavy (dokola)
function AHAdvisor_GearSpecCycle(guid)
  local cls = guid and AHAdvisor_GearClass(guid)
  local data = cls and DATA.gear and DATA.gear.classes and DATA.gear.classes[cls]
  if not (data and data.specs and #data.specs > 0) then
    state.status = "Váhy statistik nejsou (export z PC bez OneForAll?) – spec teď nejde nastavit."
    return
  end
  local cur = AHAdvisor_GearSpecOf(guid)
  DB.gearSpec = DB.gearSpec or {}
  DB.gearSpec[guid] = (cur and cur < #data.specs) and cur + 1 or 1
  state.status = "Výbava se teď hodnotí pro: " .. data.specs[DB.gearSpec[guid]].name
end

function AHAdvisor_GearSpecName(guid)
  local cls = AHAdvisor_GearClass(guid)
  local data = cls and DATA.gear and DATA.gear.classes[cls]
  local s = AHAdvisor_GearSpecOf(guid)
  return (s and data and data.specs[s] and data.specs[s].name) or "obecný (bez specu)"
end

-- o kolik item id vylepší výbavu postavy guid: { pct, delta, slot, worn, lvl, early } / { cant = true } (nenosí) /
-- false (nedá se obléct) / nil (nevím: výbava neznámá, data itemu se načítají)
function AHAdvisor_GearUpgrade(id, guid, link)
  local gd = guid and DB.gear and DB.gear[guid]
  if not (id and gd and DATA.gear) then return nil end
  local spec = AHAdvisor_GearSpecOf(guid)
  local lk = type(link) == "string" and link:match("item:[%-%d:]+") or ""
  local key = id .. "|" .. lk .. "|" .. guid .. "|" .. tostring(spec) .. "|" .. AHAdvisor_GearGen
  state.gearUp = state.gearUp or {}
  local hit = state.gearUp[key]
  if hit ~= nil then return hit end
  local c = AHAdvisor_GearItem(id, link)
  if c == nil then return nil end
  local res = false
  local wearing
  for _, s in ipairs((c and AHAdvisor_GEAR_LOC[c.loc]) or {}) do
    if gd.slots and gd.slots[s] and gd.slots[s].id == id then wearing = s end
  end
  if c then
    local w = AHAdvisor_GearWeights(gd.class, gd.level, spec)
    if not w then return nil end
    if not AHAdvisor_GearUsable(gd.class, gd.level, c) then
      res = { cant = true }
    elseif wearing then
      res = { same = true, slot = wearing, delta = 0, pct = 0, lvl = c.lvl }   -- tohle už nosíš
    else
      local function wornV(s)
        local x = gd.slots and gd.slots[s]
        if not x then return 0 end
        return x.st and AHAdvisor_GearScore(x.st, w, s) or nil
      end
      local total = 0
      for _, s in ipairs(AHAdvisor_GEAR_SLOTS) do total = total + (wornV(s) or 0) end
      local best
      if c.loc == "INVTYPE_2HWEAPON" then
        local a, b = wornV(16), wornV(17)
        if a and b then best = { slot = 16, v = AHAdvisor_GearScore(c.st, w, 16), base = a + b } end
      else
        for _, s in ipairs(AHAdvisor_GEAR_LOC[c.loc]) do
          -- jednoruční zbraň do druhé ruky jen u tříd, které umí dvě zbraně
          if not (s == 17 and c.loc == "INVTYPE_WEAPON" and not AHAdvisor_GEAR_DUAL[gd.class]) then
            local base = wornV(s)
            if base then
              local v = AHAdvisor_GearScore(c.st, w, s)
              if not best or v - base > best.v - best.base then best = { slot = s, v = v, base = base } end
            end
          end
        end
      end
      if not best then return nil end   -- statistiky toho, co nosí, ještě nejsou
      best.delta = best.v - best.base
      best.pct = total > 0 and best.delta / total or (best.delta > 0 and 1 or 0)
      best.worn = gd.slots and gd.slots[best.slot] and gd.slots[best.slot].id
      best.lvl, best.early = c.lvl, (c.lvl or 0) > (gd.level or 0)
      res = best
    end
  end
  state.gearUp[key] = res
  return res
end

-- krátký text do tabulky: „+12 % pás“ / „horší“ / „nenosíš“; nil = nic (neoblékatelné / nevím)
function AHAdvisor_GearTag(up, onlyGood)
  if not up then return nil end
  if up.cant then return (not onlyGood) and "|cff888888nenosíš|r" or nil end
  if up.same then return (not onlyGood) and "|cff888888už nosíš|r" or nil end
  local lv = up.early and string.format(" |cffff8040od lvl %d|r", up.lvl) or ""
  if up.delta > 0.05 then
    local p = up.pct * 100
    return string.format("|cff40ff40+%s %%|r %s%s", p >= 0.5 and string.format("%.0f", p) or "<1",
      AHAdvisor_GEAR_SLOTNAME[up.slot] or "?", lv)
  end
  return (not onlyGood) and "|cff888888horší|r" or nil
end

-- řádek do detailu receptu
function AHAdvisor_GearLine(out, crafter)
  if not out or not DATA.gear then return nil end
  local w = AHAdvisor_GearFor(crafter)
  if not w then return "|cffffd200Pro tebe:|r |cff888888výbavu zatím neznám – přihlas se na postavu (přečte se sama)|r" end
  local up = AHAdvisor_GearUpgrade(out, w)
  local who = AHAdvisor_ProfCharLabel(w) .. ", " .. AHAdvisor_GearSpecName(w)
  if up == false then return nil end
  if up == nil then return "|cffffd200Pro " .. who .. ":|r |cff888888načítám údaje o itemu…|r" end
  if up.cant then return "|cffffd200Pro " .. who .. ":|r |cff888888tenhle typ (zbroj / zbraň) neneseš|r" end
  if up.same then return "|cffffd200Pro " .. who .. ":|r |cff888888tenhle item už nosíš|r" end
  local worn = up.worn and AHAdvisor_ProfItemName(up.worn) or "nic"
  return string.format("|cffffd200Pro %s:|r %s  ·  %s: místo %s (hodnota %.0f -> %.0f)%s", who,
    up.delta > 0.05 and string.format("|cff40ff40vylepšení +%.1f %% výbavy|r", up.pct * 100) or "|cff888888není lepší než to, co nosíš|r",
    AHAdvisor_GEAR_SLOTNAME[up.slot] or "?", worn, up.base, up.v,
    up.early and string.format("  ·  |cffff8040obléct až od levelu %d|r", up.lvl) or "")
end

-- řádek do tooltipu itemu (4.12.): o kolik item vylepší výbavu PŘIHLÁŠENÉ postavy podle specu z Nastavení
function AHAdvisor_GearTooltip(tt, id, link)
  if not (DB and DATA.gear and id) then return end
  local me = profMe()
  if not (me and DB.gear and DB.gear[me]) then return end
  local up = AHAdvisor_GearUpgrade(id, me, link)
  if not up or up.cant then return end   -- neoblékatelné / nenosíš / data se ještě načítají
  local txt
  if up.same then
    txt = "|cff888888nosíš|r"
  else
    local p = up.pct * 100
    if math.abs(p) < 0.05 then txt = "|cff888888stejné jako to, co nosíš|r"
    elseif p > 0 then txt = string.format("|cff40ff40vylepšení +%.1f %%|r", p)
    else txt = string.format("|cffff6060horší %.1f %%|r", p) end
    txt = txt .. " |cffaaaaaa(" .. (AHAdvisor_GEAR_SLOTNAME[up.slot] or "?") .. ")|r"
      .. (up.early and string.format(" |cffff8040obléct od lvl %d|r", up.lvl) or "")
  end
  tt:AddLine(tx("|cff33ff99ForeverHelper|r |cffaaaaaa" .. AHAdvisor_GearSpecName(me) .. ":|r " .. txt))
end

-- ===== cena z aukce v tooltipu (4.12., místo Auctionatoru) =====
-- DB.seen[id] = { nejnižší cena (nil = nikdo neprodává), kusů, čas (time()) } – poslední živá cena z aukce,
-- pamatuje se i po zavření aukce / odhlášení. Obvyklá cena a prodej za den z dat PC (Data.lua mk / items / sell).
function AHAdvisor_PriceSeen(id, min, qty)
  if not (DB and id) then return end
  DB.seen = DB.seen or {}
  DB.seen[id] = { min, qty or 0, (time and time()) or 0 }
end

function AHAdvisor_AgoText(sec)   -- (globální: hlavní část souboru je na limitu 200 lokálních proměnných)
  if sec < 90 then return "teď" end
  if sec < 3600 then return string.format("před %d min", math.floor(sec / 60 + 0.5)) end
  if sec < 48 * 3600 then return string.format("před %d h", math.floor(sec / 3600 + 0.5)) end
  return string.format("před %d dny", math.floor(sec / 86400 + 0.5))
end

-- text řádku (nil = o itemu nic nevím); count = kusů ve stacku pod kurzorem (> 1 -> i cena za celý stack)
function AHAdvisor_PriceLine(id, count)
  if not id then return nil end
  local parts = {}
  local s = DB and DB.seen and DB.seen[id]
  local first
  if s then
    local ago = ((time and time()) or 0) - (s[3] or 0)
    if s[1] then
      first = s[1]
      parts[#parts + 1] = money(s[1]) .. " |cffaaaaaa(" .. AHAdvisor_AgoText(ago) .. ")|r"
    else
      parts[#parts + 1] = "|cffaaaaaanikdo neprodává (" .. AHAdvisor_AgoText(ago) .. ")|r"
    end
  end
  local mk = DATA.mk and DATA.mk[id]
  local it = (DATA.items and DATA.items[id]) or (DATA.sell and DATA.sell[id])
  local usual = (mk and mk[1]) or (it and (it.sellTarget or 0) > 0 and it.sellTarget) or nil
  local spd = (mk and mk[2]) or (it and it.spd)
  if usual then
    first = first or usual
    parts[#parts + 1] = "obvykle " .. money(usual)
  end
  if spd and spd > 0 then
    parts[#parts + 1] = "|cffaaaaaaprodá se ~" .. (spd >= 10 and string.format("%d", spd + 0.5) or string.format("%.1f", spd)) .. "/den|r"
  end
  if #parts == 0 then return nil end
  local line = "|cff33ff99Aukce:|r " .. table.concat(parts, " · ")
  if count and count > 1 and first then
    line = line .. string.format("  |cffaaaaaa(%d ks = %s)|r", count, money(first * count))
  end
  return line
end

function AHAdvisor_PriceTooltip(tt, id)
  if DB and DB.ttPrice == false then return end
  local count
  pcall(function()
    local owner = tt.GetOwner and tt:GetOwner()
    if owner and owner.count then count = tonumber(owner.count) end
  end)
  local line = AHAdvisor_PriceLine(id, count)
  if line then tt:AddLine(tx(line)) end
end

-- zaháknout tooltipy itemů (jednou): moderní klient TooltipDataProcessor, jinak OnTooltipSetItem
function AHAdvisor_GearTooltipInit()
  if AHAdvisor_GearTTDone then return end
  AHAdvisor_GearTTDone = true
  local function onItem(tt, data)
    if tt ~= GameTooltip and tt ~= ItemRefTooltip then return end   -- ne srovnávací „Equipped“ okna
    pcall(function()
      local link
      if tt.GetItem then local _, l = tt:GetItem(); link = l end
      local id = (type(data) == "table" and data.id) or (link and tonumber(link:match("item:(%d+)")))
      AHAdvisor_GearTooltip(tt, id, link)
    end)
    pcall(function()
      local id = (type(data) == "table" and data.id)
      if not id and tt.GetItem then local _, l = tt:GetItem(); id = l and tonumber(l:match("item:(%d+)")) end
      AHAdvisor_PriceTooltip(tt, id)
    end)
  end
  if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType
      and Enum.TooltipDataType.Item then
    pcall(TooltipDataProcessor.AddTooltipPostCall, Enum.TooltipDataType.Item, onItem)
  else
    for _, tt in ipairs({ GameTooltip, ItemRefTooltip }) do
      if tt and tt.HookScript then pcall(tt.HookScript, tt, "OnTooltipSetItem", function(self) onItem(self) end) end
    end
  end
end

-- tlačítko „Hodnotit pro“ (v receptech): další postava se známou výbavou × spec její třídy
function AHAdvisor_GearCycle()
  local u = AHAdvisor_ProfState()
  local crafter = u.pick and u.pick:match("^(.-)|")
  if not crafter then return end
  local gs = {}
  for g in pairs(DB.gear or {}) do gs[#gs + 1] = g end
  table.sort(gs, function(a, b)
    if (a == crafter) ~= (b == crafter) then return a == crafter end
    return a < b
  end)
  local seq = {}
  for _, g in ipairs(gs) do
    local data = DATA.gear and DATA.gear.classes[DB.gear[g].class or ""]
    for i in ipairs((data and data.specs) or {}) do seq[#seq + 1] = { g = g, s = i } end
  end
  if #seq == 0 then
    state.status = "Výbavu zatím neznám – přihlas se na postavu, addon si ji přečte sám."
    AHAdvisor_Refresh() return
  end
  local cw = AHAdvisor_GearFor(crafter)
  local cs = cw and AHAdvisor_GearSpecOf(cw)
  local nxt = 1
  for i, x in ipairs(seq) do if x.g == cw and x.s == cs then nxt = i % #seq + 1 end end
  DB.gearFor, DB.gearSpec = DB.gearFor or {}, DB.gearSpec or {}
  DB.gearFor[crafter], DB.gearSpec[seq[nxt].g] = seq[nxt].g, seq[nxt].s
  AHAdvisor_Refresh()
end

function AHAdvisor_GearButtonText(crafter)
  local w = AHAdvisor_GearFor(crafter)
  if not w then return "Hodnotit pro\n|cff888888výbava ? (přihlas postavu)|r" end
  return "Hodnotit pro\n|cffffffff" .. AHAdvisor_ProfCharLabel(w):gsub(" %(ty%)", "") .. "|r |cffaaaaaa"
    .. AHAdvisor_GearSpecName(w) .. "|r"
end

-- ===== Merchant's Favor (4.12.): recepty za Favor a nákup bedýnek (Waylaid Crate) s náplní =====
-- Data z PC (favor.py -> DATA.favor): recepty {prof, name, skill, cost, ri, out, rep} a bedýnky {id, name, fav,
-- silver, lvl, p, q, fill = {{id, n, p, q}}}. Bedýnka se naplní JEDNÍM balíkem a odevzdá v táboře obchodníků
-- (Alliance Redridge / Horde Barrens) -> Favor postavě, která ji odevzdá. Bedýnku jde použít až od jejího levelu.
-- Favor a reputaci tábora si addon přečte sám (AHAdvisor_FavorScan, DB.favor[GUID] = {n, st, t}).
AHAdvisor_FAVOR_REP = { [0] = "bez reputace", [1] = "Friendly", [2] = "Honored" }
AHAdvisor_FAV_SUFFIX = " – za Favor"
AHAdvisor_BOOST_SUFFIX = " – můj boost"
-- profese, které vyrábějí výbavu (řádek „můj boost“ v rozcestníku)
AHAdvisor_GEAR_PROFS = { Leatherworking = true, Tailoring = true, Blacksmithing = true, Engineering = true }

-- „Leatherworking – můj boost“ -> „Leatherworking“; jinak nil
function AHAdvisor_BoostBase(pn)
  local s = AHAdvisor_BOOST_SUFFIX
  if type(pn) == "string" and #pn > #s and pn:sub(-#s) == s then return pn:sub(1, -#s - 1) end
end

-- řádek rozcestníku „můj boost“ pod profesí, která vyrábí výbavu (bez počtu – spočítat by znamenalo celý seznam)
function AHAdvisor_BoostMenu(guid, pname, p)
  if p.plan or not AHAdvisor_GEAR_PROFS[pname] or not DATA.gear then return nil end
  local nameB = pname .. AHAdvisor_BOOST_SUFFIX
  return { menu = true, boostmenu = true, pick = guid .. "|" .. nameB, guid = guid, pname = nameB, p = p }
end

-- „můj boost“ (4.12.): z každého slotu nejlepší vylepšení výbavy, které si postava vyrobí – recepty, které umí,
-- i recepty za Favor, na které má skill; jen lepší než to, co nosí, a obléct teď / do AHAdvisor_GEAR_AHEAD levelů
function AHAdvisor_BoostRows(u, g, base)
  local ch = DB.prof[g]
  local p = ch and ch.profs and ch.profs[base]
  local w = AHAdvisor_GearFor(g)
  if not (p and w) then return {} end
  local lvl, rank = DB.gear[w].level or 0, tonumber(p.rank) or 0
  -- naučené recepty: stejný seznam jako v profesi (materiály, ceny, KUP fungují beze změny)
  -- výbava pro sebe = 1 kus (ne „Kolikrát vyrobit“ z profese – 20× ramen by koupilo materiál na 20 kusů)
  local keep, keepQ = u.pick, u.qty
  u.pick, u.qty = g .. "|" .. base, 1
  local ok, known = pcall(AHAdvisor_ProfList)
  u.pick, u.qty = keep, keepQ
  local best = {}
  local function consider(c, up)
    if up and not up.cant and up.delta > 0.05 and (up.lvl or 0) <= lvl + AHAdvisor_GEAR_AHEAD then
      c.gain, c.boost = up.pct, true
      local sk = AHAdvisor_GEAR_SLOTNAME[up.slot] or up.slot
      if not best[sk] or c.gain > best[sk].gain then best[sk] = c end
    end
  end
  for _, c in ipairs(ok and known or {}) do
    if not c.matrow and not c.r.fixed then consider(c, c.up) end
  end
  for _, c in ipairs(AHAdvisor_FavorRows(g, base, p)) do
    if (c.fr.skill or 0) <= rank then
      c.up = AHAdvisor_GearUpgrade(c.fr.out, w)
      consider(c, c.up)
    end
  end
  local out = {}
  for _, c in pairs(best) do out[#out + 1] = c end
  table.sort(out, function(a, b)
    if a.gain ~= b.gain then return a.gain > b.gain end
    return a.key < b.key
  end)
  return out
end

-- „Leatherworking – za Favor“ -> „Leatherworking“; jinak nil
function AHAdvisor_FavorBase(pn)
  local s = AHAdvisor_FAV_SUFFIX
  if type(pn) == "string" and #pn > #s and pn:sub(-#s) == s then return pn:sub(1, -#s - 1) end
end

-- řádek rozcestníku pod profesí: kolik receptů za Favor neumí, kolik je označených (nil = žádné / plán)
function AHAdvisor_FavorMenu(guid, pname, p)
  if p.plan or pname:find(" %-> ") or pname:find("^Favor") then return nil end
  local rows = AHAdvisor_FavorRows(guid, pname, p)
  if #rows == 0 then return nil end
  local nm, cost = 0, 0
  for _, c in ipairs(rows) do if c.marked then nm, cost = nm + 1, cost + c.fr.cost end end
  local nameF = pname .. AHAdvisor_FAV_SUFFIX
  return { menu = true, favmenu = true, pick = guid .. "|" .. nameF, guid = guid, pname = nameF, p = p,
           n = #rows, nMarked = nm, markedCost = cost }
end

function AHAdvisor_FavorScan()
  local g = profMe()
  if not (DB and g) then return end
  local n, st
  local CI = C_CurrencyInfo
  if CI and CI.GetCurrencyInfo and DB.favorCurrency then
    local info = pc(CI.GetCurrencyInfo, DB.favorCurrency)
    if type(info) == "table" and info.name == "Merchant's Favor" then n = info.quantity end
  end
  if n == nil and CI and CI.GetCurrencyListSize and CI.GetCurrencyListInfo then
    for i = 1, (pc(CI.GetCurrencyListSize) or 0) do
      local info = pc(CI.GetCurrencyListInfo, i)
      if type(info) == "table" and info.name == "Merchant's Favor" then
        n = info.quantity
        -- číslo měny, ať příště stačí GetCurrencyInfo (seznam vidí jen rozbalené skupiny)
        local link = CI.GetCurrencyListLink and pc(CI.GetCurrencyListLink, i)
        local id = type(link) == "string" and tonumber(link:match("currency:(%d+)"))
        if id then DB.favorCurrency = id end
      end
    end
  end
  local R = C_Reputation
  local nf = (R and R.GetNumFactions and pc(R.GetNumFactions)) or (GetNumFactions and pc(GetNumFactions)) or 0
  for i = 1, (type(nf) == "number" and nf or 0) do
    local name, s
    if R and R.GetFactionDataByIndex then
      local d = pc(R.GetFactionDataByIndex, i)
      if type(d) == "table" then name, s = d.name, d.reaction end
    elseif GetFactionInfo then
      local r = { pcall(GetFactionInfo, i) }
      if r[1] then name, s = r[2], r[4] end
    end
    if name == "Azeroth Commerce Authority" or (type(name) == "string" and name:find("^Durotar Supply")) then st = s end
  end
  if n == nil and st == nil then return end   -- nic nenalezeno -> nepřepisovat staré
  DB.favor = DB.favor or {}
  local old = DB.favor[g] or {}
  DB.favor[g] = { n = n or old.n, st = st or old.st, t = date("%Y-%m-%d %H:%M") }
end

-- cena za kus pro výpočet: čerstvá nejnižší z aukce, jinak z PC (p10 při exportu)
-- 4.12.: cena / počet kusů pro plán bedýnek – živá aukce (načtená při vstupu do Favor / můj boost), jinak
-- hodinový snímek z PC. Bedýnky jsou „kusy“ (approx): nejnižší cena z přehledu aukce je pořád aktuální cena.
AHAdvisor_LIVE_AGE = 300   -- s; živá cena starší než 5 min se při vstupu do zobrazení načte znovu
local function favorLive(id)
  local m = state.market[id]
  -- min = nil a qty = 0: na aukci teď nikdo neprodává (taky živý údaj – snímek by lhal)
  if m and m.t and GetTime() - m.t <= AHAdvisor_LIVE_AGE * 2 then return m end
end
function AHAdvisor_FavorUnit(id, pcPrice)
  local m = favorLive(id)
  if m then return m.min or 0 end
  return pcPrice or 0
end
function AHAdvisor_FavorQty(id, pcQ)
  local m = favorLive(id)
  if m then return m.qty or 0 end
  return pcQ or 0
end

-- itemy, na kterých plán bedýnek stojí: bedýnky do levelu + jejich náplně
function AHAdvisor_FavorLiveIDs(lvl)
  local ids, seen = {}, {}
  local function add(id)
    if id and not seen[id] and not AHAdvisor_IsVendorMat(id) then seen[id] = true; ids[#ids + 1] = id end
  end
  for _, c in ipairs((DATA.favor and DATA.favor.crates) or {}) do
    if (c.lvl or 0) <= (lvl or 0) then
      add(c.id)
      for _, b in ipairs(c.fill or {}) do add(b.id) end
    end
  end
  return ids
end

-- živé ceny pro zadané itemy (jen ty bez čerstvé ceny); připojí se k probíhajícímu načítání. Vrací počet.
function AHAdvisor_LivePrices(ids)
  if not (state.open and C_AuctionHouse and C_AuctionHouse.SearchForItemKeys) then return 0 end
  local want, now = {}, GetTime()
  for _, id in ipairs(ids) do
    local m = state.market[id]
    if not (m and m.t and now - m.t <= AHAdvisor_LIVE_AGE) and not AHAdvisor_IsVendorMat(id) then want[#want + 1] = id end
  end
  if #want == 0 then return 0 end
  if state.pricesRest or state.pricesPending then
    state.pricesRest = state.pricesRest or {}
    for _, id in ipairs(want) do table.insert(state.pricesRest, 1, id) end   -- dopředu: na tohle se čeká
    state.priceTotal = (state.priceTotal or 0) + #want
    return #want
  end
  state.pricesRest = want
  state.pricesLater, state.priceTries, state.pricesMissing = nil, nil, nil
  state.priceTotal, state.priceT0 = #want, now
  AHAdvisor_PriceChunk()
  return #want
end

-- odkud jsou ceny plánu bedýnek: "live" (vše z aukce teď), "loading" (načítá se), "snap" (hodinový snímek)
function AHAdvisor_FavorPriceSrc(lvl)
  local ids = AHAdvisor_FavorLiveIDs(lvl)
  local missing = 0
  for _, id in ipairs(ids) do if not favorLive(id) then missing = missing + 1 end end
  if missing == 0 and #ids > 0 then return "live" end
  if state.pricesRest or state.pricesPending then return "loading", missing end
  return "snap", missing
end

function AHAdvisor_FavorPriceText(lvl)
  local src, miss = AHAdvisor_FavorPriceSrc(lvl)
  if src == "live" then return "|cff40ff40ceny: aukce teď|r" end
  if src == "loading" then return "|cffffd200načítám aktuální ceny z aukce… (" .. (miss or 0) .. ")|r" end
  return "|cffff8040ceny ze snímku " .. tostring(DATA.generated or "?") .. " (" .. (miss or 0)
    .. " bez živé ceny) – klikni Obnovit ceny|r"
end

-- nejlevnější cesta k `need` Favoru pro postavu s levelem lvl: bedýnky seřazené podle ceny za 1 Favor
-- (bedýnka + nejlevnější balík − stříbro za odevzdání), každé tolik, kolik je na aukci bedýnek i náplně.
-- Vrací { {crate, k, b = balík, unit = cena 1 bedýnky s náplní} }, cena celkem, Favor celkem
function AHAdvisor_FavorRoute(need, lvl)
  local opts = {}
  for _, c in ipairs((DATA.favor and DATA.favor.crates) or {}) do
    if (c.lvl or 0) <= (lvl or 0) and (c.fav or 0) > 0 then
      local best, bestCost, bestQ
      for _, b in ipairs(c.fill or {}) do
        local cost = AHAdvisor_FavorUnit(b.id, b.p) * b.n
        local bq = AHAdvisor_FavorQty(b.id, b.q)
        if cost > 0 and bq >= b.n and (not bestCost or cost < bestCost) then best, bestCost, bestQ = b, cost, bq end
      end
      local cp = AHAdvisor_FavorUnit(c.id, c.p)
      if best and cp > 0 then
        local unit = cp + bestCost
        opts[#opts + 1] = { crate = c, b = best, unit = unit, per = (unit - (c.silver or 0)) / c.fav,
                            max = math.min(AHAdvisor_FavorQty(c.id, c.q), math.floor(bestQ / best.n)) }
      end
    end
  end
  table.sort(opts, function(a, b) if a.per ~= b.per then return a.per < b.per end return a.crate.id < b.crate.id end)
  local route, total, got, back = {}, 0, 0, 0
  if need <= 0 then return route, 0, 0, 0 end
  -- 4.12.: nejlevnější KOMBINACE na aspoň `need` Favoru (čistá cena = zaplaceno − stříbro za odevzdání).
  -- Dřív jen nejlevnější bedýnka dokola: na 150 Favoru 8× Journeyman Ingots (160) za 6,95g místo
  -- 7× Ingots + 1× Herbs (150) za 6,52g. Batoh přes Favor 0..need+max; když by chtěl víc kusů, než je na
  -- aukci, zůstane původní postup.
  local maxF = 0
  for _, o in ipairs(opts) do maxF = math.max(maxF, o.crate.fav) end
  local top = need + maxF
  local best, pick = { [0] = 0 }, {}
  for x = 1, top do
    for i, o in ipairs(opts) do
      local f = o.crate.fav
      if f <= x and best[x - f] then
        local v = best[x - f] + o.unit - (o.crate.silver or 0)
        if not best[x] or v < best[x] then best[x], pick[x] = v, i end
      end
    end
  end
  local bx
  for x = need, top do if best[x] and (not bx or best[x] < best[bx]) then bx = x end end
  local cnt, ok = {}, bx ~= nil
  local x = bx or 0
  while ok and x > 0 do
    local i = pick[x]
    cnt[i] = (cnt[i] or 0) + 1
    if cnt[i] > opts[i].max then ok = false end
    x = x - opts[i].crate.fav
  end
  for i, o in ipairs(opts) do
    local k
    if ok then
      k = cnt[i] or 0
    else
      k = got < need and math.min(o.max, math.ceil((need - got) / o.crate.fav)) or 0
    end
    if k > 0 then
      route[#route + 1] = { crate = o.crate, b = o.b, k = k, unit = o.unit, per = o.per }
      total, got, back = total + k * o.unit, got + k * o.crate.fav, back + k * (o.crate.silver or 0)
    end
  end
  return route, total, got, back
end

-- recepty za Favor pro profesi postavy, které ještě neumí (řádky pod recepty v záložce Profese)
function AHAdvisor_FavorRows(guid, pname, p)
  local out = {}
  local recs = DATA.favor and DATA.favor.recipes
  if not recs or not p or pname:find(" %-> ") or pname:find("^Favor") then return out end
  local known = {}
  for _, r in ipairs(p.recipes or {}) do if r.name then known[r.name] = true end end
  local ch = DB.prof and DB.prof[guid]
  local fav = DB.favor and DB.favor[guid]
  local marks = DB.favorPick and DB.favorPick[guid] or {}
  for i, fr in ipairs(recs) do
    if fr.prof == pname and not known[fr.name] then
      local need = math.max(0, fr.cost - ((fav and fav.n) or 0))
      local _, total, got = AHAdvisor_FavorRoute(need, ch and ch.level)
      out[#out + 1] = { favor = true, fr = fr, guid = guid, pname = pname, p = p, key = guid .. "|" .. pname .. "|f" .. i,
                        need = need, gold = total, enough = got >= need, mats = {}, vendorMiss = 0,
                        marked = marks[fr.name] and true or false,
                        r = { name = fr.name, out = fr.out }, diff = profDiff(nil) }
    end
  end
  table.sort(out, function(a, b)
    if a.fr.skill ~= b.fr.skill then return a.fr.skill < b.fr.skill end
    return a.fr.name < b.fr.name
  end)
  return out
end

-- reputace: má postava potřebnou? (st = reakce frakce 4 Neutral, 5 Friendly, 6 Honored; nil = nevím)
function AHAdvisor_FavorRepOk(guid, rep)
  local f = DB.favor and DB.favor[guid]
  if not (f and f.st) then return nil end
  return f.st >= 4 + (rep or 0)
end

function AHAdvisor_FavorFillRow(b, c)
  local fr = c.fr
  b.key, b.out = c.key, fr.out
  b.icon:SetTexture((fr.ri and itemIcon(fr.ri)) or 134939)
  b.cells.name:SetText(tx("|cffd080ff[Favor]|r " .. (fr.out and qualityColor(fr.out) or "|cffffffff") .. fr.name .. "|r"))
  local rank = tonumber(c.p and c.p.rank) or 0
  b.cells.skill:SetText(tx((rank >= (fr.skill or 0) and "|cff40ff40" or "|cffff6060") .. tostring(fr.skill or "?") .. "|r"))
  local repOk = AHAdvisor_FavorRepOk(c.guid, fr.rep)
  b.cells.who:SetText(tx(string.format("|cffffd200%d Favor|r  %s%s|r", fr.cost,
    repOk == false and "|cffff6060" or "|cffaaaaaa", AHAdvisor_FAVOR_REP[fr.rep or 0] or "?")))
  b.cells.cost:SetText(tx(c.need <= 0 and "|cff40ff40Favor máš|r" or ("~" .. coins(c.gold))))
  -- „Pro tebe“ = druhý řádek sloupce Materiál (úzké sloupce vpravo by ho usekly)
  local gtag = AHAdvisor_GearTag(c.up) or (c.up == nil and AHAdvisor_GearFor(c.guid) and "|cff888888pro tebe: ?|r")
  if gtag then
    b.cells.who:SetText(tx(string.format("|cffffd200%d Favor|r  %s%s|r\n%s", fr.cost,
      repOk == false and "|cffff6060" or "|cffaaaaaa", AHAdvisor_FAVOR_REP[fr.rep or 0] or "?", gtag)))
  end
  b.cells.value:SetText(""); b.cells.profit:SetText("")
  -- 4.12.: tlačítko = označit „chci“ (víc receptů -> jeden společný plán, velké tlačítko dole)
  b.buyBtn:SetText(tx(c.marked and "|cff40ff40[x] Chci|r\n|cff888888klik = zrušit|r"
    or "[  ] Chci\n|cff888888klik = označit|r"))
  b.sel:SetShown(state.profSel == c.key or c.marked)
end

-- označené recepty za Favor (řádky profese guid|pname): seznam, součet ceny, chybějící Favor
function AHAdvisor_FavorMarked(guid, pname)
  local ch = guid and DB.prof and DB.prof[guid]
  local rows = AHAdvisor_FavorRows(guid, pname, ch and ch.profs and ch.profs[pname])
  local list, cost = {}, 0
  for _, c in ipairs(rows) do
    if c.marked then list[#list + 1] = c; cost = cost + c.fr.cost end
  end
  local f = DB.favor and DB.favor[guid]
  return list, cost, math.max(0, cost - ((f and f.n) or 0))
end

function AHAdvisor_FavorToggle(c)
  DB.favorPick = DB.favorPick or {}
  local m = DB.favorPick[c.guid] or {}
  DB.favorPick[c.guid] = m
  m[c.fr.name] = (not m[c.fr.name]) or nil
  state.profSel = c.key
  local list, cost, need = AHAdvisor_FavorMarked(c.guid, c.pname)
  state.status = #list > 0 and string.format("Označeno: %d (celkem %d Favor, chybí %d) – plán vytvoří velké tlačítko dole.",
    #list, cost, need) or "Nic označeno."
  AHAdvisor_Refresh()
end

function AHAdvisor_FavorDetail(c)
  local fr = c.fr
  local f = DB.favor and DB.favor[c.guid]
  local ch = DB.prof and DB.prof[c.guid]
  local L = {}
  L[#L + 1] = string.format("|cffd080ffRecept za Favor:|r %s%s|r   |cff888888%s, skill %d · %s|r", fr.out and qualityColor(fr.out) or "|cffffffff",
    fr.name, c.pname, fr.skill or 0, AHAdvisor_ProfCharLabel(c.guid))
  local repOk = AHAdvisor_FavorRepOk(c.guid, fr.rep)
  L[#L + 1] = string.format("|cffffd200Cena:|r %d Favor  ·  máš %s  ·  chybí %d  ·  reputace: %s%s|r",
    fr.cost, (f and f.n) and tostring(f.n) or "? (přihlas tu postavu)", c.need,
    repOk == false and "|cffff6060" or "", (AHAdvisor_FAVOR_REP[fr.rep or 0] or "?") .. (fr.rep > 0 and " (odhad)" or "")
      .. (repOk == false and " – tu ještě nemáš" or ""))
  local gl = AHAdvisor_GearLine(fr.out, c.guid)   -- vylepšení výbavy
  if gl then L[#L + 1] = gl end
  if c.need > 0 then
    local route, total, got, back = AHAdvisor_FavorRoute(c.need, ch and ch.level)
    local parts = {}
    for _, x in ipairs(route) do
      parts[#parts + 1] = string.format("%d× %s + %d× %s (%s Favor)", x.k, x.crate.name, x.k * x.b.n,
        AHAdvisor_ProfItemName(x.b.id), x.k * x.crate.fav)
    end
    L[#L + 1] = "|cffffd200Nejlevněji:|r " .. (#parts > 0 and table.concat(parts, "  ·  ") or "na aukci teď nic vhodného")
      .. "   " .. AHAdvisor_FavorPriceText(ch and ch.level)
    L[#L + 1] = string.format("|cffffd200Celkem:|r ~%s za %d Favor, za odevzdání zpět ~%s -> čistě ~%s (~%s/Favor)%s  ·  bedýnky jen do levelu %s",
      coins(total), got, coins(back or 0), coins(total - (back or 0)),
      coins(got > 0 and math.floor((total - (back or 0)) / got) or 0),
      got < c.need and " |cffff6060– na aukci nestačí|r" or "", tostring(ch and ch.level or "?"))
  else
    L[#L + 1] = "|cff40ff40Favor máš – recept kup u prodejce profese v táboře obchodníků.|r"
  end
  local list, cost, need = AHAdvisor_FavorMarked(c.guid, c.pname)
  if #list > 0 then
    local names = {}
    for _, x in ipairs(list) do names[#names + 1] = x.fr.name .. " (" .. x.fr.cost .. ")" end
    local _, total, _, back = AHAdvisor_FavorRoute(need, ch and ch.level)
    L[#L + 1] = string.format("|cff40ff40Označené (%d):|r %s  ·  celkem %d Favor, chybí %d, ~%s (zpět za bedýnky ~%s)",
      #list, table.concat(names, ", "), cost, need, coins(total), coins(back or 0))
  end
  L[#L + 1] = "|cff888888Tlačítko u receptu = označit „chci“ (víc receptů). Velké tlačítko dole = nákupní plán bedýnek s náplní"
    .. " na označené (nic neoznačeno = na tenhle). Bedýnku naplň a odevzdej v táboře obchodníků (Alliance: Marcy Baker, Redridge – Three Corners).|r"
  return L
end

-- velké tlačítko: nákupní plán na označené recepty (nic neoznačeno = vybraný c) jako pseudo-profese
-- „Favor: …“ (KUP po položkách)
function AHAdvisor_FavorPlan(c)
  local list, cost, need = AHAdvisor_FavorMarked(c.guid, c.pname)
  if #list == 0 then list, cost, need = { c }, c.fr.cost, c.need end
  local label = #list == 1 and list[1].fr.name or string.format(#list < 5 and "%d recepty" or "%d receptů", #list)
  if need <= 0 then
    state.status = "Favor na " .. label .. " už máš – kup recept(y) u prodejce v táboře obchodníků."
    AHAdvisor_Refresh() return
  end
  local ch = DB.prof and DB.prof[c.guid]
  -- 4.12.: plán jen nad živými cenami – nejdřív aukce, pak návrh
  local psrc = AHAdvisor_FavorPriceSrc(ch and ch.level)
  if psrc ~= "live" then
    if psrc ~= "loading" then AHAdvisor_LivePrices(AHAdvisor_FavorLiveIDs(ch and ch.level)) end
    state.status = "Načítám aktuální ceny bedýnek z aukce – plán vytvořím z nich, klikni pak znovu."
    AHAdvisor_Refresh() return
  end
  if not ch then return end
  local route, _, got = AHAdvisor_FavorRoute(need, ch.level)
  if #route == 0 then
    state.status = "Na aukci teď nejsou vhodné bedýnky s náplní (zkus Obnovit ceny)."
    AHAdvisor_Refresh() return
  end
  local reag, idx = {}, {}
  local function add(id, q)
    if idx[id] then reag[idx[id]].q = reag[idx[id]].q + q
    else reag[#reag + 1] = { id = id, q = q, own = 0 }; idx[id] = #reag end
  end
  for _, x in ipairs(route) do add(x.crate.id, x.k); add(x.b.id, x.k * x.b.n) end
  local key = "Favor: " .. (#list == 1 and label or (c.pname .. " – " .. label))
  local names = {}
  for _, x in ipairs(list) do names[#names + 1] = x.fr.name end
  ch.profs = ch.profs or {}
  ch.profs[key] = { rank = c.p and c.p.rank, max = c.p and c.p.max, plan = true, favor = true, n = 1,
    t = date("%Y-%m-%d %H:%M"),
    recipes = { { name = string.format("Nákup na %d Favor (%s)", got, table.concat(names, ", ")), diff = 0, fixed = true,
                  reag = reag } } }
  state.status = string.format("Plán „%s“: %d položek. Kupuj po řadě (KUP), bedýnky naplň a odevzdej.", key, #reag)
  AHAdvisor_ProfPick(c.guid .. "|" .. key)
end

-- materiály a výrobky všech receptů (pro načtení cen; od obchodníka ne)
function AHAdvisor_ProfIDs()
  local ids, seen = {}, {}
  local function add(id)
    if id and not AHAdvisor_IsVendorMat(id) and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
  end
  for _, ch in pairs((DB and DB.prof) or {}) do
    for _, p in pairs((type(ch) == "table" and ch.profs) or {}) do
      for _, r in ipairs(p.recipes or {}) do
        add(r.out)
        for _, g in ipairs(r.reag or {}) do add(g.id) end
      end
    end
  end
  return ids
end

-- ceny, které ještě nemám (nebo starší než 10 min): přidat k probíhajícímu načítání, jinak nové kolo
function AHAdvisor_ProfPrices(force)
  if not state.open then return end
  local ids = {}
  for _, id in ipairs(AHAdvisor_ProfIDs()) do
    local m = state.market[id]
    if force or not m or GetTime() - (m.t or 0) > 600 then ids[#ids + 1] = id end
  end
  if #ids == 0 then return end
  if state.pricesRest or state.pricesPending then
    state.pricesRest = state.pricesRest or {}
    for _, id in ipairs(ids) do table.insert(state.pricesRest, id) end
    state.priceTotal = (state.priceTotal or 0) + #ids
    return
  end
  state.pricesRest = ids
  state.pricesLater, state.pricesMissing = nil, nil
  state.priceTotal, state.priceT0 = #ids, GetTime()
  AHAdvisor_PriceChunk()
end

local function profFind(key)
  if not key then return nil end
  for _, c in ipairs(AHAdvisor_ProfList()) do
    if c.key == key then return c end
  end
end

-- další materiál, který chybí a jde koupit na aukci
function AHAdvisor_ProfTarget(c)
  for _, m in ipairs((c and c.mats) or {}) do
    if m.miss > 0 and not m.vendor then return m end
  end
end

-- KUP materiálu (tlačítko v řádku / velké dole). Každý klik = jedna akce:
-- hledat -> (komodita) ověřit cenu -> koupit; kus z aukce se koupí hned z čerstvých výsledků.
function AHAdvisor_ProfBuy(key)
  key = key or state.profSel
  if not key then state.status = "Vyber recept v tabulce."; AHAdvisor_Refresh() return end
  state.profSel = key
  local c = profFind(key)
  if not c then state.profSel = nil; AHAdvisor_Refresh() return end
  if c.favor then return AHAdvisor_FavorToggle(c) end   -- recept za Favor -> označit „chci“ (plán = velké tlačítko)
  local boostQ = c.boost and 1 or nil   -- „můj boost“: materiál na 1 kus (texty níž)
  -- 3.12.: materiál „u obchodníka“, který chceš přesto z aukce (Lesser Mana Potion): klik na řádek přepne na aukci
  -- (do /reload, nebo dokud ho nemáš dost), další klik už hledá / kupuje jako u jiného materiálu
  if c.matrow and c.m.vendor and c.m.miss > 0 and not (state.ahPick and state.ahPick[c.m.id]) then
    state.ahPick = state.ahPick or {}
    state.ahPick[c.m.id] = true
    state.status = AHAdvisor_ProfItemName(c.m.id) .. ": koupíš v aukci – klikni KUP."
    AHAdvisor_Refresh() return
  end
  local u = AHAdvisor_ProfState()
  local m = AHAdvisor_ProfTarget(c)
  local a = state.armed
  if not m then
    if a and a.kind == "prof-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase); state.armed = nil end
    local vend = {}
    for _, x in ipairs(c.mats) do
      if x.miss > 0 then vend[#vend + 1] = x.miss .. "x " .. AHAdvisor_ProfItemName(x.id) end
    end
    state.status = #vend > 0 and ("Z aukce už nic nechybí. U obchodníka dokup: " .. table.concat(vend, ", ") .. ".")
      or string.format("Na %dx máš všechny materiály – vyrob v okně profese.", boostQ or u.qty)
    AHAdvisor_Refresh() return
  end
  local id, want, name = m.id, m.miss, AHAdvisor_ProfItemName(m.id)
  if a and a.kind == "prof-commodity" and a.itemID == id then
    if a.ready then
      local ok, err = pcall(C_AuctionHouse.ConfirmCommoditiesPurchase, id, a.qty)
      if ok then
        state.buying = { itemID = id, qty = a.qty, unit = a.unit, total = a.total, prof = true }
        state.status = string.format("Kupuji %dx %s za %s…", a.qty, name, money(a.total))
      else
        state.armed = nil
        state.status = "Nákup selhal: " .. tostring(err)
      end
    else
      state.status = "Ověřuji cenu u serveru – hned potom klikni ještě jednou."
    end
    AHAdvisor_Refresh() return
  end
  if a then
    if a.kind == "buy-commodity" or a.kind == "prof-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
    state.armed = nil
  end
  local r = freshResults(id)
  if not r then
    if not canQuery() then AHAdvisor_Refresh() return end
    local order = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
    C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(id), { { sortOrder = order, reverseSort = false } }, true)
    state.profPending = id
    state.status = "Hledám " .. name .. " na aukci…"
    AHAdvisor_Refresh() return
  end
  local cash = GetMoney() or 0
  if r.kind == "commodity" then
    -- nejlevnější cizí nabídky, nejvýš kolik chybí a na kolik máš peníze
    local qty, total = 0, 0
    for _, x in ipairs(r.rows or {}) do
      local avail = math.max(0, (x.qty or 0) - (x.own or 0))
      if qty < want and avail > 0 and x.unit and x.unit > 0 then
        local take = math.min(want - qty, avail)
        if total + take * x.unit > cash then take = math.floor((cash - total) / x.unit) end
        if take <= 0 then break end
        qty, total = qty + take, total + take * x.unit
      end
    end
    if qty <= 0 then
      state.status = (lowestOther(r.rows or {}) == nil) and (name .. ": na aukci teď nikdo neprodává.")
        or ("Na " .. name .. " nemáš peníze.")
      AHAdvisor_Refresh() return
    end
    local armed = { kind = "prof-commodity", itemID = id, qty = qty, est = total, ready = false }
    state.armed = armed
    local ok, err = pcall(C_AuctionHouse.StartCommoditiesPurchase, id, qty)
    if not ok then
      state.armed = nil
      state.status = "Chyba při ověření ceny: " .. tostring(err)
      AHAdvisor_Refresh() return
    end
    state.status = string.format("Ověřuji cenu: %dx %s asi za %s… pak klikni znovu (koupí).", qty, name, money(total))
    if C_Timer and C_Timer.After then
      C_Timer.After(5, function()
        if state.armed == armed and not armed.ready then
          pcall(C_AuctionHouse.CancelCommoditiesPurchase)
          state.armed = nil
          state.status = "Server nevrátil cenu (5 s) – nic se nekoupilo. Klikni znovu."
          AHAdvisor_Refresh()
        end
      end)
    end
  else
    local best
    for _, x in ipairs(r.rows or {}) do
      if not x.mine and x.buyout and x.buyout <= cash and (not best or x.unit < best.unit) then best = x end
    end
    if not best then
      state.status = (lowestOther(r.rows or {}) == nil) and (name .. ": na aukci teď nikdo neprodává.")
        or ("Na " .. name .. " nemáš peníze.")
      AHAdvisor_Refresh() return
    end
    state.profAuction = best.auctionID
    C_AuctionHouse.PlaceBid(best.auctionID, best.buyout)
    AHAdvisor_TrackItemBuy(best.auctionID, best.buyout, id)
    state.results[id] = nil
    state.status = string.format("Kupuji 1x %s za %s…", name, money(best.buyout))
  end
  AHAdvisor_Refresh()
end

-- server vrátil cenu komodity pro KUP materiálu: další klik koupí za tuhle cenu
function AHAdvisor_ProfPrice(a, unit, total)
  if type(total) ~= "number" then return end
  local during = state.buying and state.buying.itemID == a.itemID
  state.buying = nil
  local name = AHAdvisor_ProfItemName(a.itemID)
  if total > (GetMoney() or 0) then
    pcall(C_AuctionHouse.CancelCommoditiesPurchase)
    state.armed = nil
    state.status = string.format("%dx %s by stálo %s – tolik nemáš. Nic se nekoupilo.", a.qty, name, money(total))
    return
  end
  local was = a.ready and a.total or a.est
  a.ready, a.unit, a.total, a.t = true, total / math.max(1, a.qty), total, GetTime()
  if during or (was and math.abs(total - was) > math.max(1, was * 0.005)) then
    state.status = string.format("Cena se změnila: %dx %s za %s%s – klikni znovu (koupí).", a.qty, name, money(total),
      was and (" (čekal jsem " .. money(was) .. ")") or "")
  else
    state.status = string.format("Cena ověřena: %dx %s za %s – klikni znovu (koupí).", a.qty, name, money(total))
  end
end

-- výsledky hledání materiálu (i mimo plán)
function AHAdvisor_ProfGotResults(id, kind, key)
  local rows = {}
  if kind == "commodity" then
    for i = 1, (C_AuctionHouse.GetNumCommoditySearchResults(id) or 0) do
      local info = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
      if info then
        rows[#rows + 1] = { unit = info.unitPrice, qty = info.quantity,
          own = info.containsOwnerItem and (info.numOwnerItems or 0) or 0,
          mine = info.containsOwnerItem and (info.numOwnerItems or 0) >= (info.quantity or 0) }
      end
    end
  else
    for i = 1, (C_AuctionHouse.GetNumItemSearchResults(key) or 0) do
      local info = C_AuctionHouse.GetItemSearchResultInfo(key, i)
      if info and info.buyoutAmount and info.buyoutAmount > 0 then
        rows[#rows + 1] = { unit = info.buyoutAmount, qty = 1, buyout = info.buyoutAmount,
          auctionID = info.auctionID, mine = info.containsOwnerItem }
      end
    end
  end
  state.results[id] = { kind = kind, rows = rows, t = GetTime() }
  local low = lowestOther(rows)
  state.market[id] = { min = low, qty = 0, t = GetTime() }
  AHAdvisor_PriceSeen(id, low, #rows)
  scanGot(id)
  if state.profPending == id then
    state.profPending = nil
    local name = AHAdvisor_ProfItemName(id)
    state.status = low and string.format("%s: na aukci od %s/ks – klikni KUP (%s).", name, money(low),
        kind == "commodity" and "ověří cenu, další klik koupí" or "koupí")
      or (name .. ": na aukci teď nikdo neprodává.")
  end
end

-- ----- UI záložky -----
local function profCycleChar()
  local u = AHAdvisor_ProfState()
  if u.pick then return AHAdvisor_GearCycle() end   -- v receptech je tu „Hodnotit pro“ (postava + spec)
  local chars = AHAdvisor_ProfChars()
  local seq = { "all" }
  for _, g in ipairs(chars) do seq[#seq + 1] = g end
  local nxt = 1
  for i, g in ipairs(seq) do if g == u.char then nxt = i % #seq + 1 end end
  u.char, u.pick = seq[nxt], nil
  state.profScroll, state.profSel = 0, nil
  AHAdvisor_Refresh()
end

-- „< Zpět na profese“: z receptů zpátky na rozcestník
local function profBack() AHAdvisor_ProfPick(nil) end

-- 4.12.: nákupní seznam (výroba z okna Profese, nákup na skill, Favor) celý pryč: 1. klik připraví,
-- 2. klik do 5 s smaže. U seznamu výroby i v okně Profese (FHProfDB want), jinak by se při další změně vrátil.
function AHAdvisor_ProfClearArmed()
  local a, u = state.clearArm, AHAdvisor_ProfState()
  return a and a.key == u.pick and ((GetTime and GetTime()) or 0) - a.t <= 5 or false
end
function AHAdvisor_ProfClearList()
  local u = AHAdvisor_ProfState()
  local g, pn = (u.pick or ""):match("^(.-)|(.+)$")
  local ch = g and DB.prof[g]
  if not (ch and ch.profs and ch.profs[pn] and ch.profs[pn].plan) then return false end
  if not AHAdvisor_ProfClearArmed() then
    state.clearArm = { key = u.pick, t = (GetTime and GetTime()) or 0 }
    AHAdvisor_Refresh()
    return false
  end
  state.clearArm = nil
  if state.armed and state.armed.kind == "prof-commodity" then
    pcall(C_AuctionHouse.CancelCommoditiesPurchase); state.armed = nil
  end
  ch.profs[pn] = nil
  local base = pn:match("^(.-) %-> výroba$")
  local fc = base and FHProfDB and FHProfDB.chars and FHProfDB.chars[g]
  if fc and fc.want then fc.want[base] = nil end
  P("seznam " .. pn .. " smazán")
  AHAdvisor_ProfPick(nil)
  return true
end

local function profCycleQty()
  local u = AHAdvisor_ProfState()
  -- recepty za Favor: všechny -> můj boost (nejlepší na slot, do 5 levelů) -> všechna vylepšení -> všechny
  if u.pick and AHAdvisor_FavorBase((u.pick:match("|(.+)$"))) then
    u.favUp = (not u.favUp and "boost") or (u.favUp == "boost" and "all") or nil
    state.profScroll, state.profSel = 0, nil
    AHAdvisor_Refresh() return
  end
  local nxt = PROF_QTY[1]
  for i, q in ipairs(PROF_QTY) do if q == u.qty then nxt = PROF_QTY[i % #PROF_QTY + 1] end end
  u.qty = nxt
  if state.armed and state.armed.kind == "prof-commodity" then
    pcall(C_AuctionHouse.CancelCommoditiesPurchase); state.armed = nil
  end
  AHAdvisor_Refresh()
end
AHAdvisor_ProfCycleQty = profCycleQty   -- pro testy

function AHAdvisor_ProfScroll(n)
  -- rozcestník = karty: posun po bodech (kolečko 3 = 60 bodů, < > = skoro celá výška)
  if not AHAdvisor_ProfState().pick and AHAdvisor_PC.list then
    local L = AHAdvisor_PC.list
    L:ScrollBy((math.abs(n) >= MAX_ROWS_UI) and (n / math.abs(n)) * (L.viewH - ROW_H) or n * 20)
    return
  end
  local before = state.profScroll or 0
  local step = (math.abs(n) >= MAX_ROWS_UI) and n or ((n > 0) and 1 or -1)
  state.profScroll = math.max(0, before + step)
  if state.profScroll ~= before then AHAdvisor_Refresh() end
end

-- tabulka receptů + 3 přepínače dole (postava, profese, kolikrát); vytvoří se s panelem (buildUI)
function AHAdvisor_ProfBuild(top)
  if profUI.built or not frame then return end
  profUI.built = true
  AHAdvisor_PC.top = top   -- karty rozcestníku (AHAdvisor_ProfCards)
  for _, col in ipairs(PROF_COLS) do
    local hb = CreateFrame("Button", nil, frame)
    hb:SetPoint("TOPLEFT", 10 + col.x - 2, -top + 4)
    hb:SetSize(col.w + 2, HEAD_H)
    local hbg = hb:CreateTexture(nil, "BACKGROUND")
    hbg:SetAllPoints()
    hbg:SetColorTexture(1, 1, 1, col.sort and 0.07 or 0.02)
    local fs = hb:CreateFontString(nil, "OVERLAY", "FHFontNormal")
    fs:SetPoint("TOPLEFT", 4, 0)
    fs:SetPoint("BOTTOMRIGHT", -4, 0)
    fs:SetJustifyH(col.justify)
    hb.fs, hb.col = fs, col
    if col.sort then
      local hl = hb:CreateTexture(nil, "HIGHLIGHT")
      hl:SetAllPoints()
      hl:SetColorTexture(1, 0.82, 0, 0.25)
      hb:SetScript("OnClick", function(self)
        AHAdvisor_ProfState().sort = self.col.sort
        state.profScroll = 0
        AHAdvisor_Refresh()
      end)
    end
    hb:Hide()
    profUI.head[#profUI.head + 1] = hb
  end
  for i = 1, MAX_ROWS_UI do
    local b = CreateFrame("Button", nil, frame)
    b:SetSize(FRAME_W - 20, ROW_H - 2)
    b:SetPoint("TOPLEFT", 10, -(top + HEAD_H + 2) - (i - 1) * ROW_H)
    if i % 2 == 0 then
      local stripe = b:CreateTexture(nil, "BACKGROUND")
      stripe:SetAllPoints()
      stripe:SetColorTexture(1, 1, 1, 0.04)
    end
    b.sel = b:CreateTexture(nil, "BORDER")
    b.sel:SetAllPoints()
    b.sel:SetColorTexture(1, 0.82, 0, 0.22)
    b.sel:Hide()
    -- hlavička skupiny (profese jedné postavy): tmavší pruh se zlatou čarou dole
    b.hdr = b:CreateTexture(nil, "BORDER")
    b.hdr:SetAllPoints()
    b.hdr:SetColorTexture(0.35, 0.25, 0.05, 0.55)
    b.hdr:Hide()
    b.hdrLine = b:CreateTexture(nil, "OVERLAY")
    b.hdrLine:SetPoint("BOTTOMLEFT", 0, 0)
    b.hdrLine:SetPoint("BOTTOMRIGHT", 0, 0)
    b.hdrLine:SetHeight(2)
    b.hdrLine:SetColorTexture(1, 0.82, 0, 0.8)
    b.hdrLine:Hide()
    b.hdrText = b:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
    b.hdrText:SetPoint("LEFT", 8, 0)
    b.hdrText:SetWidth(FRAME_W - 40)
    b.hdrText:SetJustifyH("LEFT")
    b.hdrText:Hide()
    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.10)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetSize(ROW_H - 4, ROW_H - 4)
    b.icon:SetPoint("LEFT", 2, 0)
    b.cells = {}
    for _, col in ipairs(PROF_COLS) do
      local fs = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
      fs:SetPoint("LEFT", col.x, 0)
      fs:SetWidth(col.w)
      fs:SetJustifyH(col.justify)
      fs:SetWordWrap(false)
      if col.key == "who" then
        -- materiál: dva řádky menším písmem (každý chybějící materiál na svém řádku)
        pcall(fs.SetFontObject, fs, "FHFontHighlightSmall")
        fs:SetWordWrap(true)
        pcall(fs.SetMaxLines, fs, 2)
      end
      b.cells[col.key] = fs
    end
    b.buyBtn = CreateFrame("Button", nil, b, "UIPanelButtonTemplate")
    b.buyBtn:SetSize(224, ROW_H - 2)
    b.buyBtn:SetPoint("LEFT", 846, 0)
    pcall(b.buyBtn.SetNormalFontObject, b.buyBtn, "FHFontNormalRow")
    pcall(b.buyBtn.SetHighlightFontObject, b.buyBtn, "FHFontHighlightRow")
    b.buyBtn:SetScript("OnClick", function(self) AHAdvisor_ProfBuy(self:GetParent().key) end)
    b:SetScript("OnClick", function(self)
      if self.pick then AHAdvisor_ProfPick(self.pick) return end   -- rozcestník: otevřít profesi
      if not self.key then return end
      if state.profSel ~= self.key then
        if state.armed and state.armed.kind == "prof-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
        state.armed = nil
        state.status = ""
      end
      state.profSel = self.key
      AHAdvisor_Refresh()
    end)
    b:SetScript("OnEnter", function(self)
      if not self.out then return end
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      pcall(GameTooltip.SetItemByID, GameTooltip, self.out)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:Hide()
    profUI.rows[i] = b
  end
  -- přepínače dole (na místě Jen koupitelné / Min. zisk / Další item, které tu nejsou)
  local function small(b)
    pcall(b.SetNormalFontObject, b, "FHFontNormal")
    pcall(b.SetHighlightFontObject, b, "FHFontHighlight")
    b:Hide()
    return b
  end
  profUI.bChar = small(makeButton(frame, "Postava", 190, profCycleChar))
  profUI.bChar:SetPoint("BOTTOMLEFT", 160, 10)
  profUI.bProf = small(makeButton(frame, "< Zpět", 190, profBack))
  profUI.bProf:SetPoint("BOTTOMLEFT", 160, 10)   -- na místě Postavy (v receptech je Postava schovaná)
  profUI.bQty = small(makeButton(frame, "Vyrobit", 200, profCycleQty))
  profUI.bQty:SetPoint("BOTTOMRIGHT", -10, 10)
  -- 4.12.: v nákupním seznamu (plán) na místě Postavy: Zrušit seznam
  profUI.bClear = small(makeButton(frame, "Zrušit seznam", 190, function() AHAdvisor_ProfClearList() end))
  profUI.bClear:SetPoint("BOTTOMLEFT", 160, 10)
  -- akční tlačítko dole se k nim přizpůsobí (AHAdvisor_ActionLayout; 2.12.: překrývalo „Kolikrát vyrobit“)
  AHAdvisor_ProfBtnLeft = { profUI.bChar, profUI.bProf, profUI.bClear }
  AHAdvisor_ProfBtnRight = profUI.bQty
end

-- mimo záložku vše schovat; v záložce rozhoduje AHAdvisor_ProfRefresh (rozcestník / recepty)
function AHAdvisor_ProfShow(on)
  if not profUI.built or on then return end
  for _, hb in ipairs(profUI.head) do hb:Hide() end
  for _, b in ipairs(profUI.rows) do b:Hide() end
  profUI.bChar:Hide(); profUI.bProf:Hide(); profUI.bQty:Hide(); profUI.bClear:Hide()
  AHAdvisor_ProfCardsShow(false)
end

-- sloupec Materiál: co chybí na zvolený počet výrob, každý materiál na svém řádku (nejvýš 2 řádky);
-- všechno v bagu -> „mám vše na Nx“ (kolik výrob materiál v bagu stačí). Podrobnosti v detailu receptu.
local function profWho(c)
  if #c.mats == 0 then return "|cff888888bez materiálu|r" end
  local miss = {}
  for _, m in ipairs(c.mats) do
    if m.miss > 0 then
      miss[#miss + 1] = string.format("|cffffd200chybí %d×|r %s%s", m.miss, AHAdvisor_ProfItemName(m.id),
        m.vendor and (" |cff888888(obch." .. (m.unit and ((DB.vendor and DB.vendor[m.id]) and " " or " ~") .. coins(m.unit) or "")
          .. ")|r") or "")
    end
  end
  if #miss == 0 then return string.format("|cff40ff40mám vše na %d×|r", c.craftable) end
  if #miss > 2 then miss = { miss[1], string.format("|cff888888+ další %d materiály|r", #miss - 1) } end
  return table.concat(miss, "\n")
end

-- řádek jednoho materiálu plánu (3.12.): ikona + jméno odsazené, máš/potřeba, cena za kus, vlastní KUP
local function profFillMatRow(b, c)
  local m = c.m
  b.key, b.out = c.key, m.id
  b.icon:SetTexture(itemIcon(m.id) or 134400)
  b.cells.name:SetText(tx("    " .. qualityColor(m.id) .. AHAdvisor_ProfItemName(m.id) .. "|r"))
  b.cells.skill:SetText("")
  b.cells.who:SetText(tx(string.format("%s%d / %d|r%s", m.miss > 0 and "|cffffd200" or "|cff40ff40", m.have, m.need,
    m.miss > 0 and string.format("  |cffffd200chybí %d|r", m.miss) or "  |cff40ff40ok|r")))
  b.cells.cost:SetText(tx(m.unit and (coins(m.unit) .. "|cff888888/ks|r") or "|cff888888?|r"))
  b.cells.value:SetText(""); b.cells.profit:SetText("")
  local a = state.armed
  local txt
  if m.miss <= 0 then
    txt = "|cff40ff40Máš dost|r"
  elseif m.vendor then
    local where = AHAdvisor_VendorWhere(m.id)
    txt = "|cffaaaaaaU obchodníka" .. (where and (" " .. where) or "") .. "|r\n|cffffd200klik = koupit v aukci|r"
  elseif a and a.kind == "prof-commodity" and a.itemID == m.id and state.profSel == c.key then
    txt = a.ready and string.format("|cff40ff40KOUPIT %d ks|r\n%s", a.qty, coins(a.total)) or "Ověřuji cenu…"
  elseif state.profPending == m.id and state.profSel == c.key then
    txt = "Hledám…"
  else
    txt = string.format("KUP %d ks\n%s", m.miss, m.unit and ("~" .. coins(m.unit * m.miss))
      or "|cffaaaaaacena ? (Obnovit ceny)|r")
  end
  b.buyBtn:SetText(tx(txt))
  b.sel:SetShown(state.profSel == c.key)
end

local function profFillRow(b, c, u)
  local head = (c.menu or c.charhead) and true or false
  -- zlatý pruh jen u hlavičky postavy; profese pod ní jako běžné (klikací) řádky
  b.hdr:SetShown(c.charhead and true or false); b.hdrLine:SetShown(c.charhead and true or false)
  b.hdrText:SetShown(head)
  b.icon:SetShown(not head); b.buyBtn:SetShown(not head)
  for _, fs in pairs(b.cells) do fs:SetShown(not head) end
  b.pick = c.pick
  if head then
    b.key, b.out = nil, nil
    -- zvýrazněná profese v rozcestníku (pohyb klávesami / tlačítky Decku, A = otevřít)
    b.sel:SetShown(c.menu and c.pick == state.profFocus or false)
    b.hdrText:ClearAllPoints()
    if c.charhead then
      b.hdrText:SetPoint("LEFT", 8, 0)
      b.hdrText:SetText(tx(AHAdvisor_ProfCharLabel(c.guid) .. (c.t and ("   |cff888888recepty načteny " .. c.t:sub(6) .. "|r") or "")))
    elseif c.boostmenu then
      -- 4.12.: nejlepší výbava, kterou si vyrobíš (naučené + za Favor se skillem), z každého slotu jedna
      b.hdrText:SetPoint("LEFT", 60, 0)
      b.hdrText:SetText(tx(string.format("|cff40ff40%s – můj boost|r      |cffaaaaaanejlepší výbava, co si vyrobíš (umíš i za Favor), %s|r      |cffffd200otevřít >|r",
        AHAdvisor_BoostBase(c.pname) or c.pname, AHAdvisor_GearAheadText())))
    elseif c.favmenu then
      -- 4.12.: recepty za Favor té profese (vlastní seznam), odsazené pod profesí
      local f = DB.favor and DB.favor[c.guid]
      b.hdrText:SetPoint("LEFT", 60, 0)
      b.hdrText:SetText(tx(string.format("|cffd080ff%s|r      |cffaaaaaa%d receptů neumíš%s%s|r      |cffffd200otevřít >|r",
        (AHAdvisor_FavorBase(c.pname) or c.pname) .. " – recepty za Favor", c.n,
        (f and f.n) and ("  ·  máš " .. f.n .. " Favor") or "",
        c.nMarked > 0 and string.format("  ·  |cff40ff40označeno %d (%d Favor)|cffaaaaaa", c.nMarked, c.markedCost) or "")))
    elseif type(c.pname) == "string" and c.pname:find(" %-> výroba$") then
      -- 4.12.: seznam „Chci vyrobit“ z okna Profese (suroviny sečtené)
      local r = c.p.recipes and c.p.recipes[1]
      local what = r and r.name and r.name:gsub("^Výroba: ", "") or ""
      if #what > 70 then what = what:sub(1, 67) .. "…" end
      b.hdrText:SetPoint("LEFT", 40, 0)
      b.hdrText:SetText(tx(string.format("|cff40c0ffChci vyrobit (%s)|r  |cffaaaaaa%s · %d surovin|r      |cffffd200nakoupit >|r",
        c.pname:gsub(" %-> výroba$", ""), what, r and r.reag and #r.reag or 0)))
    else
      -- profese postavy: skill, kolik receptů / se ziskem / dá skill
      b.hdrText:SetPoint("LEFT", 40, 0)
      b.hdrText:SetText(tx(string.format("|cffffd200%s|r  |cffffffff%s/%s|r      |cffaaaaaa%d receptů  ·  |cff40ff40%d se ziskem|cffaaaaaa  ·  |cffff8040%d dá skill|r      |cffffd200otevřít >|r",
        c.pname, tostring(c.p.rank or "?"), tostring(c.p.max or "?"), c.n, c.nProfit, c.nSkill)))
    end
    return
  end
  if c.matrow then return profFillMatRow(b, c) end
  if c.favor then return AHAdvisor_FavorFillRow(b, c) end
  if c.r.fixed then
    -- 3.12.: plán z okna Profese = hlavička skupiny (pod ní jeho materiály); dřív vypadal jako recept s „?“
    -- („co to je, neměly by tam být jen ty položky pod tím?“)
    local nMiss, nAll = 0, #c.mats
    for _, m in ipairs(c.mats) do if (m.miss or 0) > 0 then nMiss = nMiss + 1 end end
    b.key, b.out = c.key, nil
    b.icon:SetTexture(134939)   -- svitek
    b.cells.name:SetText(tx("|cffffd200PLÁN:|r |cffffffff" .. ((c.r.name or "?"):gsub("^N.-kup na ", "")) .. "|r"))
    b.cells.skill:SetText("")
    b.cells.who:SetText(tx(nMiss > 0 and string.format("|cffffd200chybí %d z %d materiálů|r", nMiss, nAll)
      or "|cff40ff40máš všechno|r"))
    b.cells.cost:SetText(tx(c.buyCost and c.buyCost > 0 and ("|cff888888dokoupit|r " .. coins(c.buyCost)) or ""))
    b.cells.value:SetText(""); b.cells.profit:SetText("")
    local a, tgt = state.armed, AHAdvisor_ProfTarget(c)
    local txt
    if tgt and a and a.kind == "prof-commodity" and a.itemID == tgt.id and state.profSel == c.key then
      txt = a.ready and string.format("|cff40ff40KOUPIT %d ks|r\n%s", a.qty, coins(a.total)) or "Ověřuji cenu…"
    elseif tgt and state.profPending == tgt.id and state.profSel == c.key then
      txt = "Hledám…"
    elseif tgt then
      txt = "KUP vše po řadě\n" .. (c.buyKnown and ("~" .. coins(c.buyCost)) or "|cffaaaaaacena ? (Obnovit ceny)|r")
    elseif c.vendorMiss > 0 then
      txt = "|cffaaaaaaZbytek u obchodníka|r"
    else
      txt = "|cff40ff40Máš vše na plán|r"
    end
    b.buyBtn:SetText(tx(txt))
    b.sel:SetShown(state.profSel == c.key)
    return
  end
  b.key, b.out = c.key, c.r.out
  b.icon:SetTexture(c.r.out and itemIcon(c.r.out) or 134400)
  -- 4.12.: vylepšení výbavy krátce před názvem („+12%“, oranžově = obléct až od vyššího levelu); slot a level v detailu
  local gtag
  if c.up and not c.up.cant and c.up.delta > 0.05 then
    local p = c.up.pct * 100
    gtag = string.format("%s+%s%%%s|r ", c.up.early and "|cffff8040" or "|cff40ff40", p >= 0.5 and string.format("%.0f", p) or "<1",
      c.boost and (" " .. (AHAdvisor_GEAR_SLOTNAME[c.up.slot] or "")) or "")
  end
  b.cells.name:SetText(tx((gtag or "") .. (c.r.out and qualityColor(c.r.out) or "|cffffffff")
    .. (c.r.name or "?") .. "|r" .. (c.outN > 1 and string.format(" |cff888888(%gx)|r", c.outN) or "")))
  b.cells.skill:SetText(tx(c.diff[2]))
  b.cells.who:SetText(tx(profWho(c)))
  b.cells.cost:SetText(tx(c.cost and coins(c.cost) or "|cff888888?|r"))
  b.cells.value:SetText(tx(c.value and (coins(c.value) .. (c.vsrc == "vendor" and " |cff888888ob.|r" or ""))
    or "|cff888888?|r"))
  b.cells.profit:SetText(tx(c.profit and ((c.profit >= 0 and "|cff40ff40+" or "|cffff6060") .. coins(c.profit) .. "|r")
    or "|cff888888?|r"))
  if c.boost then b.cells.value:SetText(""); b.cells.profit:SetText("") end   -- „můj boost“: pro sebe, neprodáváš
  local a = state.armed
  local tgt = AHAdvisor_ProfTarget(c)
  local txt
  if tgt and a and a.kind == "prof-commodity" and a.itemID == tgt.id and state.profSel == c.key then
    txt = a.ready and string.format("|cff40ff40KOUPIT %d ks|r\n%s", a.qty, coins(a.total)) or "Ověřuji cenu…"
  elseif tgt and state.profPending == tgt.id and state.profSel == c.key then
    txt = "Hledám…"
  elseif tgt then
    txt = string.format("KUP mat. na %s\n%s", c.r.fixed and "plán" or (u.qty .. "x"), c.buyKnown and ("~" .. coins(c.buyCost))
      or (c.buyCost > 0 and ("~" .. coins(c.buyCost) .. " + ?") or "|cffaaaaaacena ? (Obnovit ceny)|r"))
  elseif c.vendorMiss > 0 then
    txt = "|cffaaaaaaZbytek u obchodníka|r"
  elseif #c.mats > 0 then
    txt = string.format("|cff40ff40Mám vše na %s|r", c.r.fixed and "plán" or (u.qty .. "x"))
  else
    txt = "|cff888888bez materiálu|r"
  end
  b.buyBtn:SetText(tx(txt))
  b.sel:SetShown(state.profSel == c.key)
end

local function profDetail(c, u)
  local L = {}
  local me = profMe()
  L[#L + 1] = string.format("%s%s|r   |cff888888%s %s/%s · %s|r   skill: %s", c.r.out and qualityColor(c.r.out) or "|cffffffff",
    c.r.name or "?", c.pname, tostring(c.p.rank or "?"), tostring(c.p.max or "?"), AHAdvisor_ProfCharLabel(c.guid), c.diff[2])
  local parts = {}
  for _, m in ipairs(c.mats) do
    local vs = DB.vendor and DB.vendor[m.id]
    local where = m.vendor and AHAdvisor_VendorWhere(m.id)
    local price = m.vendor and ((vs and vs.p) and ("obchodník " .. coins(vs.p))
        or ("obchodník ~" .. (m.unit and coins(m.unit) or "?"))) .. (where and (" – " .. where) or "")
      or (m.unit and (coins(m.unit) .. "/ks") or (m.src == "none" and "|cffff6060nikdo neprodává|r" or "cena ?"))
    parts[#parts + 1] = string.format("%s %d/%d%s (%s)", AHAdvisor_ProfItemName(m.id), m.have, m.need,
      m.miss > 0 and (" |cffffd200chybí " .. m.miss .. "|r") or " |cff40ff40ok|r", price)
  end
  L[#L + 1] = string.format("|cffffd200Na %s:|r %s", c.r.fixed and "plán (z okna Profese)" or (u.qty .. "x"),
    #parts > 0 and table.concat(parts, "  ·  ") or "bez materiálu")
  local gl = not c.r.fixed and AHAdvisor_GearLine(c.r.out, c.guid)   -- 4.12.: vylepšení výbavy
  if gl then L[#L + 1] = gl end
  if c.r.out then
    L[#L + 1] = string.format("|cffffd200Výrobek:|r %s%s  ·  aukce %s  ·  obchodník %s  ->  vynese ~%s/ks výroby",
      AHAdvisor_ProfItemName(c.r.out), c.outN > 1 and string.format(" (%gx)", c.outN) or "",
      c.ahUnit and (coins(c.ahUnit) .. " (po poplatku " .. coins(c.ahUnit * (1 - (DATA.cut or 0.05))) .. ")")
        or "|cff888888nikdo / ?|r",
      c.vendUnit and coins(c.vendUnit) or "–", c.value and coins(c.value) or "?")
  end
  L[#L + 1] = string.format("|cffffd200Materiál na 1x:|r %s  ·  |cffffd200zisk/ks:|r %s  ·  |cffffd200na %dx dokoupit z aukce:|r %s%s",
    c.cost and coins(c.cost) or "?",
    c.profit and ((c.profit >= 0 and "|cff40ff40+" or "|cffff6060") .. coins(c.profit) .. "|r") or "?",
    u.qty, c.buyN > 0 and ((c.buyKnown and "~" or "~? ") .. coins(c.buyCost)) or "nic",
    c.profit and c.profit < 0 and "  |cff888888(ztráta – vyplatí se jen kvůli skillu)|r" or "")
  if c.guid ~= me then
    L[#L + 1] = "|cff66ccffRecept je jiné postavy: v bagu počítám tuhle postavu – nakoupený materiál jí pošli poštou.|r"
  end
  L[#L + 1] = "|cff888888KUP: 1. klik vyhledá, 2. ověří cenu, 3. koupí – pak další materiál. Vyrábíš sám v okně profese.|r"
  return L
end

-- ===== graf ceny u receptu (3.12.) =====
-- tlačítko „Graf ceny“ -> výrobek, „Další graf“ -> materiály (jen ty, ke kterým PC zná historii), pak zpět na detail.
-- Item bez plánu (krátká historie) má z PC jen řadu cen DATA.ph -> stačí na graf (jméno ze hry).
AHAdvisor_PhCache = {}
function AHAdvisor_PhItem(id)
  local h = DATA.ph and DATA.ph[id]
  if not h then return nil end
  local it = AHAdvisor_PhCache[id] or { hist = h }
  it.name = AHAdvisor_ProfItemName(id)
  AHAdvisor_PhCache[id] = it
  return it
end

function AHAdvisor_ProfChartIDs(c)
  local ids, seen = {}, {}
  local function add(id)
    local it = id and item(id)
    if id and not seen[id] and ((it and it.hist) or (DATA.ph and DATA.ph[id])) then seen[id] = true; ids[#ids + 1] = id end
  end
  add(c.r.out)
  for _, m in ipairs(c.mats or {}) do add(m.id) end
  return ids
end

function AHAdvisor_ProfChartLabel()
  local i = state.profChart
  if not i then return "Graf ceny" end
  return (state.profChartIDs or {})[i + 1] and "Další graf" or "Zpět na detail"
end

function AHAdvisor_ProfChartStep()
  if not state.profSel then return end
  local i = (state.profChart or 0) + 1
  state.profChart = (state.profChartIDs or {})[i] and i or nil
  state.profChartKey = state.profSel
  AHAdvisor_Refresh()
end

function AHAdvisor_ProfRefresh()
  if not profUI.built then return end
  local u = AHAdvisor_ProfState()
  local list = AHAdvisor_ProfList()
  local picked = u.pick ~= nil
  local off = math.max(0, math.min(state.profScroll or 0, math.max(0, #list - MAX_ROWS_UI)))
  state.profScroll = off
  local show = picked and #list > MAX_ROWS_UI
  scrollUp:SetShown(show); scrollDown:SetShown(show); pageText:SetShown(show)
  if show then
    pageText:SetText(string.format("%d-%d/%d", off + 1, math.min(#list, off + MAX_ROWS_UI), #list))
    scrollUp:SetEnabled(off > 0)
    scrollDown:SetEnabled(off + MAX_ROWS_UI < #list)
  end
  -- 4.12.: rozcestník = karty (AHAdvisor_ProfCards), recepty = tabulka
  AHAdvisor_ProfCardsShow(not picked)
  if not picked then
    AHAdvisor_ProfCards(list)
    if AHAdvisor_PC.crumb then AHAdvisor_PC.crumb:SetText(tx(AHAdvisor_ProfCrumb(nil, u.char))) end
  end
  -- 4.12.: pohled „recepty za Favor“ má vlastní sloupce (řazení podle skillu, hlavička se neřadí)
  local favView = picked and AHAdvisor_FavorBase((u.pick:match("|(.+)$"))) ~= nil
  local favHead = { name = "Recept za Favor", skill = "Skill", who = "Cena · pro tebe", cost = "Bedýnky ~zlato",
                    value = "", profit = "" }
  local boostView = picked and AHAdvisor_BoostBase((u.pick:match("|(.+)$"))) ~= nil
  -- 4.12.: vstup do „za Favor“ / „můj boost“ = hned živé ceny z aukce (bedýnky + náplně + materiály v seznamu),
  -- návrh se pak počítá z nich, ne z hodinového snímku. Jednou za vstup; Obnovit ceny je načte znovu.
  if favView or boostView then
    if state.liveView ~= u.pick then
      state.liveView = u.pick
      local g = u.pick:match("^(.-)|")
      local ch = DB.prof and DB.prof[g]
      local ids = AHAdvisor_FavorLiveIDs(ch and ch.level)
      for _, c in ipairs(list) do
        for _, m in ipairs(c.mats or {}) do if m.id then ids[#ids + 1] = m.id end end
      end
      state.liveIDs = ids
      AHAdvisor_LivePrices(ids)
    end
  else
    state.liveView, state.liveIDs = nil, nil
  end
  -- „můj boost“: všechno na 1 kus (výbava pro sebe), Kolikrát vyrobit tu neplatí
  local uRow = boostView and setmetatable({ qty = 1 }, { __index = u }) or u
  for _, hb in ipairs(profUI.head) do
    local active = hb.col.sort and hb.col.sort == u.sort
    if favView then
      hb.fs:SetText(tx(favHead[hb.col.key] or ""))
    elseif boostView then
      -- „můj boost“: řazeno podle vylepšení (hlavička neřadí); Favor řádky mají cenu ve Favoru ve sloupci Materiál
      local bh = { name = "Nejlepší pro tebe (slot)", cost = "Cena", value = "", profit = "" }
      hb.fs:SetText(tx(bh[hb.col.key] or hb.col.label))
    else
      hb.fs:SetText(tx(active and ("|cffffffff" .. hb.col.label .. " v|r") or hb.col.label))
    end
    hb:SetShown(picked)   -- hlavička sloupců jen u receptů, ne v rozcestníku
  end
  for i = 1, MAX_ROWS_UI do
    local b, c = profUI.rows[i], picked and list[off + i] or nil
    if c then profFillRow(b, c, uRow); b:Show() else b:Hide(); b.key, b.pick, b.out = nil, nil, nil end
  end
  local chars = AHAdvisor_ProfChars()
  -- rozcestník: Postava (filtr); recepty: Vyrobit Nx (zpět na profese = „< Zpět“ nahoře vedle záložek)
  -- 4.12.: v receptech je na místě Postavy „Hodnotit pro“ (postava + spec pro vylepšení výbavy; ne u plánů);
  -- v receptech za Favor místo Kolikrát vyrobit přepínač „jen vylepšení“
  local pickG, pickP = (u.pick or ""):match("^(.-)|(.+)$")
  local pickProf = pickG and DB.prof[pickG] and DB.prof[pickG].profs and DB.prof[pickG].profs[pickP]
  local gearBtn = picked and DATA.gear and (favView or boostView or (pickProf and not pickProf.plan)) and true or false
  profUI.bChar:SetShown(not picked or gearBtn); profUI.bProf:Hide(); profUI.bQty:SetShown(picked and not boostView)
  local planList = picked and pickProf and pickProf.plan and not gearBtn and true or false
  profUI.bClear:SetShown(planList)
  if planList then
    profUI.bClear:SetText(tx(AHAdvisor_ProfClearArmed() and "|cffffd200POTVRDIT|r\nsmazat celý seznam"
      or "Zrušit seznam\n|cff888888(2 kliky)|r"))
  end
  if gearBtn then
    profUI.bChar:SetText(tx(AHAdvisor_GearButtonText(pickG)))
  else
    profUI.bChar:SetText(tx("Postava\n|cffffffff" .. (u.char == "all" and "všechny" or AHAdvisor_ProfCharLabel(u.char)) .. "|r"))
  end
  -- 4.12.: drobečky „Profese > postava > profese > pohled“ (zpět: „< Zpět“ nahoře)
  local pickLabel = picked and AHAdvisor_ProfCrumb(u.pick) or nil
  if favView then
    local fm = u.favUp == "boost" and ("můj boost (" .. AHAdvisor_GearAheadText() .. ")")
      or (u.favUp and "všechna vylepšení") or "všechny"
    profUI.bQty:SetText(tx("Zobrazit\n|cffffffff" .. fm .. "|r  |cff888888(klik = další)|r"))
  else
    profUI.bQty:SetText(tx(string.format("Kolikrát vyrobit\n|cffffffff%d×|r  |cff888888(klik = další)|r", u.qty)))
  end
  if AHAdvisor_ActionLayout then AHAdvisor_ActionLayout() end   -- akční tlačítko mezi Postava / Kolikrát
  local sel
  for _, c in ipairs(list) do if c.key and c.key == state.profSel then sel = c end end
  if not sel then state.profSel = nil end
  -- graf: jen u receptu, ve kterém byl zapnutý (jiný recept -> zpět na detail)
  if not sel or state.profChartKey ~= sel.key then state.profChart = nil end
  state.profChartIDs = sel and AHAdvisor_ProfChartIDs(sel) or {}
  if state.profChart and not state.profChartIDs[state.profChart] then state.profChart = nil end
  local lines
  if #chars == 0 then
    lines = { "Zatím neznám žádné recepty. Na každé postavě jednou otevři okno profese (a u kuchaře / první pomoci taky) –",
      "addon si naučené recepty přečte sám a uloží je k té postavě. Pak se tu ukážou všechny postavy." }
  elseif not picked then
    lines = { "Klik na kartu profese = rozbalí její pohledy: Recepty, Plán na skill, Můj boost, Za Favor. Klik na pohled ho otevře.",
      "|cff888888Šipkami po pohledech, hlavní akce otevře. Tlačítkem Postava dole ukážeš profese jen jedné postavy.|r" }
  elseif boostView and not sel then
    local g, pn = u.pick:match("^(.-)|(.+)$")
    local w = AHAdvisor_GearFor(g)
    lines = { pickLabel,
      not w and "|cffff8040Výbavu zatím neznám – přihlas se na postavu, addon si ji přečte sám.|r"
        or (#list == 0 and string.format("Nic, co si vyrobíš, tě teď nevylepší (pro %s, itemy do levelu %d).",
          AHAdvisor_GearSpecName(w), DB.gear[w].level + AHAdvisor_GEAR_AHEAD))
        or string.format("Z každého slotu to nejlepší pro |cffffffff%s|r, co je lepší než to, co nosíš – obléct do levelu %d.",
          AHAdvisor_GearSpecName(w), DB.gear[w].level + AHAdvisor_GEAR_AHEAD),
      "|cff888888Recepty, které umíš (KUP materiálu jako v profesi), i |cffd080ff[Favor]|cff888888 recepty, na které máš skill (tlačítko = označit, velké dole = plán bedýnek).|r",
      AHAdvisor_FavorPriceText(DB.prof[g] and DB.prof[g].level) }
  elseif favView and not sel then
    local g, pn = u.pick:match("^(.-)|(.+)$")
    local base = AHAdvisor_FavorBase(pn)
    local f = DB.favor and DB.favor[g]
    local ml, mc, mn = AHAdvisor_FavorMarked(g, base)
    lines = { pickLabel .. string.format("   |cff888888máš %s Merchant's Favor|r", (f and f.n) and tostring(f.n) or "?"),
      "Recepty, které ještě neumíš. Tlačítko u receptu = označit „chci“, velké tlačítko dole = nákupní plán bedýnek s náplní na označené.",
      #ml > 0 and string.format("|cff40ff40Označeno %d|r: celkem %d Favor, chybí %d.", #ml, mc, mn)
        or "|cff888888Zatím nic označeno. Klik na řádek = detail (kolik bedýnek, co do nich).|r",
      AHAdvisor_FavorPriceText(DB.prof[g] and DB.prof[g].level) }
    if u.favUp == "boost" then
      local w = AHAdvisor_GearFor(g)
      lines[#lines + 1] = not w and "|cffff8040Můj boost: výbavu zatím neznám – přihlas se na postavu.|r"
        or (#list == 0 and string.format("|cffff8040Můj boost: nic z receptů za Favor tě teď nevylepší (itemy do levelu %d).|r",
          DB.gear[w].level + AHAdvisor_GEAR_AHEAD))
        or string.format("|cff40ff40Můj boost:|r z každého slotu nejlepší vylepšení, obléct do levelu %d.",
          DB.gear[w].level + AHAdvisor_GEAR_AHEAD)
    end
  elseif not sel then
    lines = { pickLabel, "Klikni na recept – ukážu materiály, co máš v bagu, co chybí a kolik to stojí.",
      "Řadit: klik na Skill / Mat./ks / Zisk/ks v hlavičce. Zpět na profese: „< Zpět“ nahoře. Dole: kolikrát vyrobit.",
      "|cff888888Ceny: z aukce (nejlevnější nabídka); výrobek po 5 % poplatku, nebo co dá obchodník, když je to víc.|r" }
  elseif sel.favor then
    lines = AHAdvisor_FavorDetail(sel)
  else
    lines = profDetail(sel, uRow)
  end
  if state.status ~= "" then lines[#lines + 1] = "|cffffffff" .. state.status .. "|r" end
  detail:SetText(state.profChart and "" or tx(table.concat(lines, "\n")))
  -- graf (výrobek / materiál) místo textu detailu; tlačítko „Graf ceny“ je vidět u každého receptu s historií
  local cid = state.profChartIDs[state.profChart or 1]
  state.profChartCost = (state.profChart and sel and cid == sel.r.out and sel.cost)
    and math.floor(sel.cost / math.max(1, sel.outN or 1)) or nil
  AHAdvisor_DrawChart(cid)
  -- velké tlačítko dole = KUP dalšího materiálu u vybraného receptu
  local label
  if not picked then
    local f = state.profFocus and state.profFocus:match("|(.+)$")
    label = f and ("Otevřít " .. f) or "Vyber profesi"
  elseif AHAdvisor_FavorMainRow() then
    local fc = AHAdvisor_FavorMainRow()
    local list, _, need = AHAdvisor_FavorMarked(fc.guid, fc.pname)
    if #list == 0 then need = fc.need end
    local ch = DB.prof and DB.prof[fc.guid]
    local _, total, _, back = AHAdvisor_FavorRoute(need, ch and ch.level)
    local psrc = AHAdvisor_FavorPriceSrc(ch and ch.level)
    label = need <= 0 and "Favor máš – recepty kup v táboře obchodníků"
      or psrc == "loading" and "Čekám na aktuální ceny z aukce…"
      or string.format("Plán bedýnek%s: %d Favor (~%s, zpět ~%s)", #list > 1 and (" na " .. #list .. " recepty") or "",
        need, money(total), money(back or 0))
  elseif not sel then
    label = "Vyber recept v tabulce"
  else
    local tgt = AHAdvisor_ProfTarget(sel)
    local a = state.armed
    if not tgt then
      label = sel.vendorMiss > 0 and "Z aukce nic nechybí – zbytek u obchodníka"
        or string.format("Na %dx máš vše – vyrob v okně profese", uRow.qty)
    elseif a and a.kind == "prof-commodity" and a.itemID == tgt.id then
      label = a.ready and string.format("|cff40ff40KOUPIT|r %dx %s za %s", a.qty, AHAdvisor_ProfItemName(tgt.id), money(a.total))
        or "Ověřuji cenu…"
    elseif state.profPending == tgt.id then
      label = "Hledám " .. AHAdvisor_ProfItemName(tgt.id) .. "…"
    else
      label = string.format("KUP %s – chybí %d ks%s", AHAdvisor_ProfItemName(tgt.id), tgt.miss,
        tgt.unit and ("  (~" .. money(tgt.unit * tgt.miss) .. ")") or "")
    end
  end
  AHAdvisor_SetBtnText(bAction, tx(label))
end

-- ===== ovládání tlačítky Decku (1.12.) =====
-- Klávesy (Bindings.xml) se ve Steam Input namapují na tlačítka Decku: nahoru/dolů = řádek, A = hlavní
-- akce, B = Zpět, LB/RB = záložky. Každé zmáčknutí = jedna akce, nic neběží samo. Když panel není
-- otevřený, klávesy nic nedělají.
local function uiOpen() return frame and frame:IsShown() and true or false end

-- vybrat jiný řádek (delta -1 nahoru / +1 dolů); wrap = za posledním zase první (tlačítko Další item)
function AHAdvisor_Move(delta, wrap)
  if not uiOpen() then return end
  local tab = state.tab
  if tab == "set" then return end
  if tab == "prof" then AHAdvisor_ProfMove(delta) return end
  if tab == "own" then AHAdvisor_OwnMove(delta) return end
  local list
  if tab == "sell" then list = sellList() else itemList(); list = state.buyAll or {} end
  if #list == 0 then return end
  local cur
  for i, id in ipairs(list) do if id == state.selected then cur = i end end
  local nxt = cur and (cur + delta) or (delta > 0 and 1 or #list)
  if wrap then nxt = (nxt - 1) % #list + 1 else nxt = math.max(1, math.min(#list, nxt)) end
  if nxt == cur then return end
  local id = list[nxt]
  if tab == "sell" then
    if state.armed and state.armed.itemID ~= id then state.armed = nil end
    state.selected, state.mode, state.status = id, "sell", ""
    local so = state.sellScroll or 0
    if nxt <= so then state.sellScroll = nxt - 1
    elseif nxt > so + MAX_ROWS_UI then state.sellScroll = nxt - MAX_ROWS_UI end
  else
    selectItem(id)
    -- stejně jako klik na řádek: nabídky na aukci (jedno hledání), nebo ověření ceny
    if state.open and not AHAdvisor_SearchedRecently(id) then doSearch(id) else AHAdvisor_PreQuote(id) end
    -- vybraný řádek musí být na stránce vidět
    if nxt <= state.scroll then state.scroll = nxt - 1
    elseif nxt > state.scroll + MAX_ROWS_UI then state.scroll = nxt - MAX_ROWS_UI end
  end
  AHAdvisor_Refresh()
end

-- Moje aukce: pohyb po viditelných řádcích (vybraný = graf aukce), na okraji posunout stránku
function AHAdvisor_OwnMove(delta)
  local function rows()
    local r = {}
    for i = 1, MAX_ROWS_UI do
      local b = ownRows[i]
      if b and b:IsShown() and b.itemID and item(b.itemID) then r[#r + 1] = b end
    end
    return r
  end
  local r = rows()
  local s, cur = state.ownSel, nil
  for i, b in ipairs(r) do
    if s and b.itemID == s.id and math.floor((b.ownUnit or 0) + 0.5) == s.unit then cur = i end
  end
  local nxt = cur and (cur + delta) or (delta > 0 and 1 or #r)
  if nxt < 1 or nxt > #r then
    if not cur then return end
    local before = state.ownScroll or 0
    state.ownScroll = math.max(0, before + delta)
    AHAdvisor_Refresh()
    if (state.ownScroll or 0) == before then return end
    r = rows()
    nxt = delta > 0 and #r or 1
  end
  local b = r[nxt]
  if b then
    state.ownSel = nil          -- OwnSelect přepíná: nejdřív zrušit, ať se vybere (ne zavře)
    AHAdvisor_OwnSelect(b)
  end
end

-- Profese: rozcestník = posun zvýraznění profese (A otevře), recepty = posun výběru receptu
-- ===== Profese: rozcestník jako karty (4.12. večer) =====
-- Uživatel: „ne tabulka se stránkováním – karty, rozbalit a pod tím další věci, breadcrumb“. Každá profese
-- postavy = karta (skill s pruhem, počty receptů); klik na kartu = rozbalit / sbalit; uvnitř podkarty pohledů:
-- Recepty, Plán na skill, Můj boost, Za Favor, Plán bedýnek. Seznam „Chci vyrobit“ = vlastní karta nahoře.
-- Bez stránkování: posun kolečkem / < > nahoře; šipky (AHAdvisor_ProfMove) jdou po podkartách a posunou je
-- do pohledu. Data = AHAdvisor_ProfList() rozcestníku, vykreslí je společná komponenta FH.CardList
-- (suite/Common.lua – stejné karty má okno Profese i hlavní okno). Vše globální (limit 200 locals).
AHAdvisor_PC = {}

-- drobečky: „Profese > Druid 22 > Leatherworking > Za Favor“ (pick = "GUID|profese" nebo nil)
function AHAdvisor_ProfCrumb(pick, charFilter)
  local parts = { "|cffffd200Profese|r" }
  if not pick then
    parts[2] = "|cffffffff" .. ((charFilter == nil or charFilter == "all") and "všechny postavy"
      or AHAdvisor_ProfCharLabel(charFilter)) .. "|r"
    return table.concat(parts, "  |cff888888>|r  ")
  end
  local g, pn = pick:match("^(.-)|(.+)$")
  local base, view
  if AHAdvisor_FavorBase(pn) then base, view = AHAdvisor_FavorBase(pn), "Za Favor"
  elseif AHAdvisor_BoostBase(pn) then base, view = AHAdvisor_BoostBase(pn), "Můj boost"
  elseif pn:find(" %-> plan$") then base, view = pn:gsub(" %-> plan$", ""), "Plán na skill"
  elseif pn:find(" %-> výroba$") then base, view = pn:gsub(" %-> výroba$", ""), "Chci vyrobit"
  elseif pn:find("^Favor: ") then base, view = pn:match("^Favor: (.-) – ") or "Favor", "Plán bedýnek"
  else base, view = pn, "Recepty" end
  parts[#parts + 1] = "|cffaaaaaa" .. AHAdvisor_ProfCharLabel(g) .. "|r"
  parts[#parts + 1] = "|cffffd200" .. base .. "|r"
  parts[#parts + 1] = "|cffffffff" .. view .. "|r"
  return table.concat(parts, "  |cff888888>|r  ")
end

-- rozcestník -> sekce (postavy) s kartami; order = picky v pořadí na obrazovce (pro šipky)
function AHAdvisor_ProfCardGroups(list)
  local sections, cur = {}, nil
  local RANK = { recipes = 1, plan = 2, boost = 3, favor = 4, crate = 5 }
  for _, m in ipairs(list) do
    if m.charhead then
      cur = { guid = m.guid, t = m.t, items = {} }
      sections[#sections + 1] = cur
    elseif m.menu and cur then
      cur.items[#cur.items + 1] = m
    end
  end
  local order = {}
  for _, sec in ipairs(sections) do
    local want, profs, other, byBase = {}, {}, {}, {}
    -- 1. průchod: skutečné profese (karty)
    for _, m in ipairs(sec.items) do
      local pn = m.pname or ""
      if not (m.favmenu or m.boostmenu or pn:find(" %-> ") or pn:find("^Favor: ")) then
        local card = { kind = "prof", m = m, key = m.pick, subs = { { kind = "recipes", m = m, pick = m.pick } } }
        profs[#profs + 1] = card
        byBase[pn] = card
      end
    end
    -- 2. průchod: pohledy pod svou profesi; „chci vyrobit“ nahoru; neznámá základní profese = vlastní karta
    for _, m in ipairs(sec.items) do
      local pn = m.pname or ""
      local kind, base
      if m.favmenu then kind, base = "favor", AHAdvisor_FavorBase(pn)
      elseif m.boostmenu then kind, base = "boost", AHAdvisor_BoostBase(pn)
      elseif pn:find(" %-> výroba$") then want[#want + 1] = { kind = "want", m = m, pick = m.pick }
      elseif pn:find(" %-> plan$") then kind, base = "plan", (pn:gsub(" %-> plan$", ""))
      elseif pn:find("^Favor: ") then kind, base = "crate", pn:match("^Favor: (.-) – ") end
      if kind then
        local card = base and byBase[base]
        if card then card.subs[#card.subs + 1] = { kind = kind, m = m, pick = m.pick }
        else other[#other + 1] = { kind = "other", m = m, pick = m.pick } end
      end
    end
    for _, card in ipairs(profs) do
      table.sort(card.subs, function(a, b) return RANK[a.kind] < RANK[b.kind] end)
    end
    table.sort(profs, function(a, b) return (a.m.pname or "") < (b.m.pname or "") end)
    sec.cards = {}
    for _, c in ipairs(want) do sec.cards[#sec.cards + 1] = c; order[#order + 1] = c.pick end
    for _, c in ipairs(profs) do
      sec.cards[#sec.cards + 1] = c
      for _, s in ipairs(c.subs) do order[#order + 1] = s.pick end
    end
    for _, c in ipairs(other) do sec.cards[#sec.cards + 1] = c; order[#order + 1] = c.pick end
  end
  return sections, order
end

function AHAdvisor_ProfCardsBuild()
  local P = AHAdvisor_PC
  if P.list or not frame or not P.top then return end
  local top = P.top
  -- drobečky v pruhu, kde jsou u receptů hlavičky sloupců
  P.crumb = frame:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  P.crumb:SetPoint("LEFT", frame, "TOPLEFT", 20, -top + 4 - HEAD_H / 2)
  P.crumb:SetWidth(900)
  P.crumb:SetJustifyH("LEFT")
  P.crumb:SetWordWrap(false)
  P.crumb:Hide()
  -- společná komponenta karet (suite/Common.lua FH.CardList); kolečko řeší okno (AHAdvisor_ProfScroll)
  local L = FH.CardList(frame, FRAME_W - 20, MAX_ROWS_UI * ROW_H - 2)
  L.box:SetPoint("TOPLEFT", 10, -(top + HEAD_H + 2))
  L.box:Hide()
  L.onScroll = function(l, maxS)
    if not l.box:IsShown() then return end
    local more = maxS > 0
    scrollUp:SetShown(more); scrollDown:SetShown(more); pageText:Hide()
    if more then scrollUp:SetEnabled(l.scroll > 0); scrollDown:SetEnabled(l.scroll < maxS) end
  end
  P.list, P.box, P.viewH = L, L.box, L.viewH
end

-- text podkarty podle druhu pohledu
function AHAdvisor_PCSubText(s)
  local m, k = s.m, s.kind
  if k == "recipes" then
    return "|cffffd200Recepty|r", string.format("%d receptů\n|cff40ff40%d se ziskem|r  ·  |cffff8040%d dá skill|r",
      m.n or 0, m.nProfit or 0, m.nSkill or 0)
  elseif k == "plan" then
    return "|cff40c0ffPlán na skill|r", string.format("nákup materiálu na plán\nskill %s/%s",
      tostring(m.p and m.p.rank or "?"), tostring(m.p and m.p.max or "?"))
  elseif k == "boost" then
    return "|cff40ff40Můj boost|r", "nejlepší výbava, co si vyrobíš\n" .. AHAdvisor_GearAheadText()
  elseif k == "favor" then
    local f = DB.favor and DB.favor[m.guid]
    return "|cffd080ffZa Favor|r", string.format("%d receptů neumíš%s%s", m.n or 0,
      (f and f.n) and ("\nmáš " .. f.n .. " Favor") or "",
      (m.nMarked or 0) > 0 and string.format("  ·  |cff40ff40označeno %d|r", m.nMarked) or "")
  elseif k == "crate" then
    local lbl = (m.pname or ""):gsub("^Favor: ", ""):gsub("^.- – ", "")
    return "|cffd080ffPlán bedýnek|r", "nákup bedýnek s náplní\n" .. lbl
  end
  return m.pname or "?", ""
end

function AHAdvisor_ProfCards(list)
  AHAdvisor_ProfCardsBuild()
  local P = AHAdvisor_PC
  if not P.list then return end
  local u = AHAdvisor_ProfState()
  u.open = u.open or {}
  local groups, order = AHAdvisor_ProfCardGroups(list)
  P.order = order
  local ACC = { recipes = { 1, 0.82, 0 }, plan = { 0.25, 0.75, 1 }, boost = { 0.25, 1, 0.25 },
                favor = { 0.82, 0.5, 1 }, crate = { 0.82, 0.5, 1 } }
  local function pick(d) AHAdvisor_ProfPick(d.key) end
  local function toggle(d, open) u.open[d.key] = open; AHAdvisor_Refresh() end   -- pamatuje se (true/false)
  local sections = {}
  for _, g in ipairs(groups) do
    local sec = { title = AHAdvisor_ProfCharLabel(g.guid)
      .. (g.t and ("   |cff888888recepty načteny " .. g.t:sub(6) .. "|r") or ""), cards = {} }
    for _, cd in ipairs(g.cards) do
      local m = cd.m
      if cd.kind == "prof" then
        local subs, focusIn = {}, false
        for _, s in ipairs(cd.subs) do
          local tt, tb = AHAdvisor_PCSubText(s)
          local f = s.pick == state.profFocus
          focusIn = focusIn or f
          subs[#subs + 1] = { key = s.pick, title = tt, text = tb, accent = ACC[s.kind], onClick = pick, focus = f }
        end
        -- nil = nerozhodnuto: rozbalit, když je uvnitř zvýrazněný pohled (šipky)
        local open = u.open[cd.key] == true or (u.open[cd.key] == nil and focusIn)
        sec.cards[#sec.cards + 1] = { key = cd.key, title = m.pname, rank = m.p and m.p.rank, max = m.p and m.p.max,
          stats = string.format("%d receptů  ·  |cff40ff40%d se ziskem|r  ·  |cffff8040%d dá skill|r",
            m.n or 0, m.nProfit or 0, m.nSkill or 0),
          open = open, onToggle = toggle, subs = subs }
      elseif cd.kind == "want" then
        local r = m.p and m.p.recipes and m.p.recipes[1]
        local what = r and r.name and r.name:gsub("^Výroba: ", "") or ""
        sec.cards[#sec.cards + 1] = { key = cd.pick, onClick = pick, focus = cd.pick == state.profFocus,
          title = "|cff40c0ffChci vyrobit (" .. (m.pname:gsub(" %-> výroba$", "")) .. ")|r",
          stats = string.format("%s  ·  %d surovin", what, r and r.reag and #r.reag or 0), act = "|cffffd200nakoupit >|r" }
      else
        sec.cards[#sec.cards + 1] = { key = cd.pick, onClick = pick, focus = cd.pick == state.profFocus,
          title = m.pname or "?", stats = "nákupní plán" }
      end
    end
    sections[#sections + 1] = sec
  end
  P.list:Render(sections, P.wantFocus)   -- šipky / hlavní akce: zvýrazněné posunout do pohledu
  P.wantFocus = nil
  P.contentH = P.list.contentH
end

function AHAdvisor_ProfCardsShow(on)
  local P = AHAdvisor_PC
  if not P.box then return end
  P.box:SetShown(on and true or false)
  P.crumb:SetShown(on and true or false)
end

-- text karty / podkarty s daným pickem (pro testy)
function AHAdvisor_ProfCardText(pick)
  return AHAdvisor_PC.list and AHAdvisor_PC.list:Text(pick) or nil
end

function AHAdvisor_ProfMove(delta)
  local u = AHAdvisor_ProfState()
  local list = AHAdvisor_ProfList()
  local keys = {}
  if not u.pick then
    -- karty: pořadí jako na obrazovce (podkarty pod svou profesí)
    local _, order = AHAdvisor_ProfCardGroups(list)
    for i, k in ipairs(order) do keys[#keys + 1] = { k = k, i = i } end
    AHAdvisor_PC.wantFocus = true
  end
  for i, c in ipairs(u.pick and list or {}) do
    local k = c.key
    if k then keys[#keys + 1] = { k = k, i = i } end
  end
  if #keys == 0 then return end
  local curK = u.pick and state.profSel or state.profFocus
  local cur
  for j, x in ipairs(keys) do if x.k == curK then cur = j end end
  local nxt = cur and (cur + delta) or (delta > 0 and 1 or #keys)
  nxt = math.max(1, math.min(#keys, nxt))
  local x = keys[nxt]
  if u.pick then
    if state.profSel ~= x.k and state.armed and state.armed.kind == "prof-commodity" then
      pcall(C_AuctionHouse.CancelCommoditiesPurchase); state.armed = nil
    end
    state.profSel = x.k
  else
    state.profFocus = x.k
  end
  state.status = ""
  -- řádek musí být na stránce vidět (i s hlavičkou postavy nad první profesí)
  local top = state.profScroll or 0
  if x.i <= top + 1 then state.profScroll = math.max(0, x.i - 2)
  elseif x.i > top + MAX_ROWS_UI then state.profScroll = x.i - MAX_ROWS_UI end
  AHAdvisor_Refresh()
end

-- hlavní akce v Profesích: rozcestník = otevřít zvýrazněnou profesi, recepty = KUP materiálu
function AHAdvisor_ProfMain()
  local u = AHAdvisor_ProfState()
  if not u.pick then
    if state.profFocus then AHAdvisor_ProfPick(state.profFocus) end
    return
  end
  -- recepty za Favor: plán bedýnek na označené (vybraný řádek Favor, nebo nic vybraného a něco označeno)
  local fc = AHAdvisor_FavorMainRow()
  if fc then return AHAdvisor_FavorPlan(fc) end
  AHAdvisor_ProfBuy(state.profSel)
end

-- řádek, pro který velké tlačítko dělá plán bedýnek: vybraný recept za Favor, jinak (nic nevybráno)
-- první označený v otevřené profesi
function AHAdvisor_FavorMainRow()
  local first
  for _, c in ipairs(AHAdvisor_ProfList()) do
    if c.favor and c.key == state.profSel then return c end
    if c.favor and c.marked and not first then first = c end
  end
  if not state.profSel then return first end
end

-- co udělá Zpět (nil = nic): stejné pořadí všude – graf -> detail / výběr -> profese
function AHAdvisor_BackWhat()
  local t = state.tab
  if t == "set" then return nil end
  if t == "prof" then
    local u = DB and DB.profUI or {}
    if state.profSel and state.profChart then return "graf" end
    if state.profSel then return "recept" end
    if u.pick then return "profese" end
    return nil
  end
  if t == "own" then return state.ownSel and "graf" or nil end
  if state.selected and item(state.selected) then return state.chart and "graf" or "detail" end
  return nil
end

function AHAdvisor_Back()
  if not uiOpen() then return end
  local what = AHAdvisor_BackWhat()
  if not what then return end
  local t = state.tab
  if t == "prof" then
    if what == "graf" then state.profChart = nil; AHAdvisor_Refresh() return end   -- graf -> detail receptu
    if state.armed and state.armed.kind == "prof-commodity" then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
    state.armed, state.status = nil, ""
    if what == "recept" then state.profSel = nil; AHAdvisor_Refresh() else AHAdvisor_ProfPick(nil) end
    return
  end
  if t == "own" then state.ownSel = nil; AHAdvisor_Refresh() return end
  if what == "graf" then state.chart = false; AHAdvisor_Refresh() return end
  if t == "buy" then AHAdvisor_Deselect() return end
  -- Prodej: zrušit výběr (připravené vystavení se zruší, nic se nevystaví)
  state.selected, state.armed, state.status = nil, nil, ""
  AHAdvisor_Refresh()
end

-- záložka vlevo / vpravo (dokola)
local TAB_ORDER = { "buy", "sell", "own", "prof", "set" }
function AHAdvisor_TabStep(d)
  if not uiOpen() then return end
  local cur = 1
  for i, t in ipairs(TAB_ORDER) do if t == state.tab then cur = i end end
  AHAdvisor_SetTab(TAB_ORDER[(cur - 1 + d) % #TAB_ORDER + 1])
end

-- graf ceny vybraného itemu (Nákup / Prodej) zapnout / vypnout
function AHAdvisor_ToggleChart()
  if not uiOpen() then return end
  if state.tab == "prof" then AHAdvisor_ProfChartStep() return end
  if (state.tab == "buy" or state.tab == "sell") and state.selected and item(state.selected) then
    state.chart = not state.chart
    AHAdvisor_Refresh()
  end
end

-- tlačítko „< Zpět“ vpravo vedle záložek: vždy na stejném místě, šedé, když není kam se vrátit
function AHAdvisor_BackBtnUpdate()
  local b = AHAdvisor_BackBtn
  if not b then return end
  local what = AHAdvisor_BackWhat()
  local sub = { graf = "zavřít graf", detail = "zavřít detail", recept = "zavřít recept", profese = "na profese" }
  -- 4.12.: tlačítko má výšku záložky – 2 řádky jen písmem nejvýš 12 (jinak lezly přes okraj)
  pcall(b.SetNormalFontObject, b, what and "FHFontNormalRow" or "FHFontNormal")
  pcall(b.SetHighlightFontObject, b, what and "FHFontHighlightRow" or "FHFontHighlight")
  pcall(b.SetDisabledFontObject, b, what and "FHFontNormalRow" or "FHFontNormal")
  b:SetText(tx(what and ("< Zpět\n|cffffffff" .. sub[what] .. "|r") or "|cff777777< Zpět|r"))
  b:SetEnabled(what ~= nil)
end

-- ===== záložka Nastavení (1.12.) =====
-- Všechno, co šlo jen přepínačem dole nebo příkazem /aha, velkými tlačítky: klik = další možnost.
-- Ukládá se hned (SavedVariables účtu na tomhle zařízení).
local setUI = { rows = {} }
AHAdvisor_SetUI = setUI   -- pro testy
local SET_HIT = { 0.5, 0.6, 0.7, 0.8, 0.9 }
local SET_RESERVE = { 500, 2000, 5000, 10000, 20000 }
local function setCycle(list, cur)
  for i, v in ipairs(list) do if math.abs(v - cur) < 1e-9 then return list[i % #list + 1] end end
  return list[1]
end
local function pct(x) return math.floor((x or 0) * 100 + 0.5) .. " %" end
local SET_ROWS = {
  { label = "Jen koupitelné",
    value = function() return DB.buyableTop ~= false and "|cff40ff40zapnuto|r" or "|cffaaaaaavypnuto – vše|r" end,
    desc = function()
      return "Nákup ukazuje jen řádky s tlačítkem KUP." .. (DB.buyableTop ~= false
        and string.format(" Teď schováno %d itemů.", state.hiddenN or 0) or " Teď vidíš všechny itemy z plánu.")
    end,
    click = function() DB.buyableTop = (DB.buyableTop == false); state.scroll = 0 end },
  { label = "Min. zisk",
    value = function() local v = AHAdvisor_MinProfit(); return v > 0 and coins(v) or "žádný" end,
    desc = function() return "KUP jen když je „Zisk celkem“ (sloupec v Nákupu) aspoň tolik – drobné nákupy se za riziko nevyplatí." end,
    click = function() DB.minProfit = setCycle(MIN_PROFITS, AHAdvisor_MinProfit()); state.scroll = 0; AHAdvisor_FreezeBuyable() end },
  { label = "Min. výnos",
    value = function() local r = AHAdvisor_MinRoi(); return r > 0 and pct(r) or "žádný" end,
    desc = function() return "KUP jen když je „Výnos“ (marže × jak často se to prodá) aspoň tolik." end,
    click = function() DB.minRoi = setCycle(MIN_ROIS, AHAdvisor_MinRoi()); state.scroll = 0; AHAdvisor_FreezeBuyable() end },
  { label = "Min. vyšlo",
    value = function() return pct(DB.minHit or 0.7) end,
    desc = function() return "Nákup ukazuje jen itemy, které se v posledních dnech prodaly se ziskem aspoň v tolika % dní." end,
    click = function() DB.minHit = setCycle(SET_HIT, DB.minHit or 0.7); state.scroll = 0; AHAdvisor_FreezeBuyable() end },
  { label = "Rezerva",
    value = function() return coins(DB.reserve or RESERVE_DEFAULT) end,
    desc = function()
      return "Tolik zlata addon na nákup nepoužije (zálohy za znovuvystavení). Platí víc z: tahle částka a 24h záloha za to, co máš na aukci a v bagu – teď "
        .. coins(AHAdvisor_Reserve()) .. "."
    end,
    click = function() DB.reserve = setCycle(SET_RESERVE, DB.reserve or RESERVE_DEFAULT); reserveCache.t = -10 end },
  { label = "Cena prodeje",
    value = function() return AHAdvisor_SELL_MODE_NAME[DB.sellMode or "auto"] end,
    desc = function()
      local m = DB.sellMode or "auto"
      return (m == "high" and "Všude Dráž (nejvyšší cena, která se podle dat prodávala), kde to jde – i u koupeného. Když aukce propadne, příště normální."
        or m == "normal" and "Všude normální cena (podle fronty a obvyklé ceny). Dráž jen ručně klikem na cenu."
        or "Dráž jen u nasbíraného (nekoupeného), jinak normální.")
        .. " Klik na cenu v Prodeji to pro jeden item přepne."
    end,
    click = function() AHAdvisor_CycleSellMode() end },
  { label = "Ztráta u vyrobených",
    value = function()
      local v = AHAdvisor_CraftLoss()
      return v >= 1 and "|cffaaaaaabez hranice|r" or (v == 0 and "žádná" or ("nejvýš " .. pct(v)))
    end,
    desc = function()
      return "Vyrobené věci se prodávají jako koupené: výrobní cena = nákupní, cena podle trhu a zisk, když jde. "
        .. "Pod výrobní cenu nejvýš o tolik (vyrábělo se hlavně na skill); „bez hranice“ = jen podle trhu."
    end,
    click = function() DB.craftLoss = setCycle({ 0, 0.10, 0.20, 0.30, 1 }, AHAdvisor_CraftLoss()) end },
  { label = "Velikost okna",
    value = function() return DB.fit == false and "menší okno" or "celá obrazovka" end,
    desc = function() return "Celá obrazovka = panel přes celé okno hry. Menší okno jde posunout tažením za panel." end,
    click = function() AHAdvisor_ToggleFit() end },
  -- 4.12.: spec pro hodnocení výbavy přihlášené postavy (klient Forever ho z talentů neprozradí)
  { label = "Spec (výbava)",
    value = function() return AHAdvisor_GearSpecName(profMe() or "") end,
    desc = function()
      return "Podle čeho se hodnotí výbava této postavy: řádek ForeverHelper v tooltipu itemu, „Pro tebe“ a „můj boost“ v Profesích. "
        .. "Pamatuje se u každé postavy zvlášť (Feral = Cat nebo Bear)."
    end,
    click = function() AHAdvisor_GearSpecCycle(profMe()) end },
  -- 4.12.: malé texty (podřádky, ceny, tlačítka KUP, panely u obchodníka) na Decku nečitelné
  -- 4.12. večer: „Velikost zobrazení“ se jmény stupňů (suite/Common.lua FH.DISPLAY_SIZES)
  { label = "Velikost zobrazení",
    value = function() return FH.DisplayLabel(DB.fontSmall or FH.FONT_SMALL_DEFAULT) end,
    desc = function() return FH.DISPLAY_DESC end,
    click = function()
      DB.fontSmall = FH.DisplayNext(DB.fontSmall or FH.FONT_SMALL_DEFAULT)
      FH.SetSmallFont(DB.fontSmall)
    end },
}

-- 4.12.: stejné řádky i v hlavním okně ForeverHelperu (záložka Aukce, hub/addon/Hub)
AHAdvisor_SET_ROWS = SET_ROWS

function AHAdvisor_SetBuild(top)
  if setUI.built or not frame then return end
  setUI.built = true
  -- 4.12.: řádky se rozloží podle výšky popisu (AHAdvisor_SetLayout); sloupce užší, popis širší (méně řádků)
  setUI.top0 = -(top + 8)
  for i, def in ipairs(SET_ROWS) do
    local y = setUI.top0 - (i - 1) * 47
    local row = { def = def }
    row.bg = frame:CreateTexture(nil, "BACKGROUND")
    row.bg:SetPoint("TOPLEFT", 10, y + 4)
    row.bg:SetSize(FRAME_W - 20, 44)
    row.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.04 or 0.0)
    row.label = frame:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
    row.label:SetPoint("TOPLEFT", 24, y - 10)
    row.label:SetText(tx(def.label))
    row.btn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    row.btn:SetSize(220, 40)
    row.btn:SetPoint("TOPLEFT", 250, y)
    pcall(row.btn.SetNormalFontObject, row.btn, "FHFontNormalLarge")
    pcall(row.btn.SetHighlightFontObject, row.btn, "FHFontHighlightLarge")
    row.btn:SetScript("OnClick", function() def.click(); AHAdvisor_Refresh() end)
    row.desc = frame:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    row.desc:SetPoint("TOPLEFT", 484, y - 2)
    row.desc:SetWidth(FRAME_W - 500)
    row.desc:SetJustifyH("LEFT")
    row.desc:SetWordWrap(true)
    row.desc:SetTextColor(0.75, 0.75, 0.75)
    setUI.rows[i] = row
  end
  AHAdvisor_SetShow(false)
end

function AHAdvisor_SetShow(on)
  if not setUI.built then return end
  if AHAdvisor_Sep then AHAdvisor_Sep:SetShown(not on) end
  for _, row in ipairs(setUI.rows) do
    row.bg:SetShown(on); row.label:SetShown(on); row.btn:SetShown(on); row.desc:SetShown(on)
  end
end

function AHAdvisor_SetRefresh()
  if not setUI.built then return end
  local y = setUI.top0
  for _, row in ipairs(setUI.rows) do
    row.btn:SetText(tx(row.def.value()))
    row.desc:SetText(tx(row.def.desc()))
    -- výška řádku podle popisu (při velkém písmu má popis 3 řádky a kreslil se přes další řádek)
    if y then
      local dh = row.desc:GetStringHeight()
      local h = math.max(44, (type(dh) == "number" and dh or 0) + 8)
      row.bg:ClearAllPoints(); row.bg:SetPoint("TOPLEFT", 10, y + 4); row.bg:SetSize(FRAME_W - 20, h)
      row.label:ClearAllPoints(); row.label:SetPoint("TOPLEFT", 24, y - 10)
      row.btn:ClearAllPoints(); row.btn:SetPoint("TOPLEFT", 250, y)
      row.desc:ClearAllPoints(); row.desc:SetPoint("TOPLEFT", 484, y - 2)
      y = y - h - 3
    end
  end
  scrollUp:Hide(); scrollDown:Hide(); pageText:Hide()
  -- poznámka pod posledním řádkem nastavení (na pevném místě detailu ho 7. řádek překrýval, 3.12.);
  -- Refresh ji v ostatních záložkách vrací na místo (AHAdvisor_DetailLayout)
  local last = setUI.rows[#setUI.rows]
  detail:ClearAllPoints()
  detail:SetPoint("TOPLEFT", last.bg, "BOTTOMLEFT", 14, -16)
  detail:SetPoint("TOPRIGHT", last.bg, "BOTTOMRIGHT", -14, -16)
  detail:SetText(tx("Klik na tlačítko = další možnost. Ukládá se hned a platí pro všechny postavy na tomhle zařízení."
    .. (state.status ~= "" and ("\n|cffffffff" .. state.status .. "|r") or "")))
end

-- ===================== deník chyb (DB.errlog) =====================
-- Chyby Lua (všech addonů), červené hlášky hry u aukce, neúspěšné nákupy a akce, které hra addonu
-- nedovolila. Ukládá se se SavedVariables (při /reload nebo odhlášení); čte advise.py --errors.
-- Jen zápis do paměti, nic nekliká ani nikam neposílá.
AHAdvisor_ERRLOG_MAX = 300

function AHAdvisor_LogCtx()
  local c = { open = state.open and true or nil, sel = state.selected, mode = state.mode,
    pending = state.pendingBuy, money = GetMoney and GetMoney() or nil }
  if type(state.status) == "string" and state.status ~= "" then c.status = state.status:sub(1, 200) end
  local a = state.armed
  if a then c.armed = tostring(a.kind) .. " " .. tostring(a.itemID) .. " x" .. tostring(a.qty) end
  local b = state.buying
  if b then c.buying = tostring(b.itemID) .. " x" .. tostring(b.qty) .. " za " .. tostring(b.total) end
  local q = state.quote
  if q then c.quote = tostring(q.itemID) .. " x" .. tostring(q.qty) .. " za " .. tostring(q.total) end
  -- posledních pár akcí u aukce s časem před chybou: „Start 13466 x14 -2.1s; Price 48524 -1.0s“
  local tr, now = AHAdvisor_trail or {}, GetTime and GetTime() or 0
  if #tr > 0 then
    local parts = {}
    for _, e in ipairs(tr) do parts[#parts + 1] = string.format("%s %.1fs", e.s, e.t - now) end
    c.trail = table.concat(parts, "; ")
  end
  return c
end

-- stopa: posledních 8 volání aukce (Start/Confirm/Cancel nákupu komodity, PlaceBid, vystavení) a odpovědí
-- serveru; jen v paměti, zapíše se k chybě (3.12.: chyba 10 přišla mezi Start a Cancel, nevíme přesně kdy)
function AHAdvisor_Trail(s)
  AHAdvisor_trail = AHAdvisor_trail or {}
  table.insert(AHAdvisor_trail, { s = s, t = GetTime and GetTime() or 0 })
  while #AHAdvisor_trail > 8 do table.remove(AHAdvisor_trail, 1) end
end

function AHAdvisor_HookTrail()
  local function hook(name, fmt)
    if C_AuctionHouse[name] then
      hooksecurefunc(C_AuctionHouse, name, function(...)
        pcall(function(...) AHAdvisor_Trail(fmt(...)) end, ...)
      end)
    end
  end
  hook("StartCommoditiesPurchase", function(id, q) return "Start " .. tostring(id) .. " x" .. tostring(q) end)
  hook("ConfirmCommoditiesPurchase", function(id, q) return "Confirm " .. tostring(id) .. " x" .. tostring(q) end)
  hook("CancelCommoditiesPurchase", function() return "Cancel" end)
  hook("PlaceBid", function(aid, bid) return "PlaceBid " .. tostring(aid) .. " " .. tostring(bid) end)
  hook("PostCommodity", function(_, d, q, p) return "PostCommodity x" .. tostring(q) .. " " .. tostring(p) end)
  hook("PostItem", function(_, d, q) return "PostItem x" .. tostring(q) end)
end

-- vrátí true, když se zapsal nový záznam (stejná chyba hned po sobě se jen počítá: n, last)
function AHAdvisor_Log(kind, msg, extra)
  if not DB then return end
  DB.errlog = DB.errlog or {}
  local m = tostring(msg or ""):sub(1, 600)
  local t = date("%Y-%m-%d %H:%M:%S")
  local last = DB.errlog[#DB.errlog]
  if last and last.kind == kind and last.msg == m then
    last.n, last.last = (last.n or 1) + 1, t
    return false
  end
  local e = { t = t, kind = kind, msg = m, ctx = AHAdvisor_LogCtx() }
  for k, v in pairs(extra or {}) do e[k] = v end
  table.insert(DB.errlog, e)
  while #DB.errlog > AHAdvisor_ERRLOG_MAX do table.remove(DB.errlog, 1) end
  return true
end

-- volá hlavní OnEvent jako první; true = událost jen pro deník (hlavní handler ji dál neřeší)
local TRAIL_EVENTS = { COMMODITY_PRICE_UPDATED = "Price", COMMODITY_PRICE_UNAVAILABLE = "PriceUnavailable",
  COMMODITY_PURCHASE_SUCCEEDED = "Bought", COMMODITY_PURCHASE_FAILED = "BuyFailed",
  AUCTION_HOUSE_AUCTION_CREATED = "Posted", AUCTION_HOUSE_SHOW_ERROR = "Error" }
function AHAdvisor_LogEvent(event, a1, a2, a3)
  local tn = TRAIL_EVENTS[event]
  if tn then
    -- Price: a1 = cena/ks, a2 = celkem; Error: a1 = kód
    pcall(AHAdvisor_Trail, tn .. (a1 ~= nil and (" " .. tostring(a1)) or "") .. (event == "COMMODITY_PRICE_UPDATED" and (" " .. tostring(a2)) or ""))
  end
  if event == "PLAYER_ENTERING_WORLD" then
    -- obsluhu chyb převzít až po načtení všech addonů (ať ji jiný addon hned nepřepíše) a jen jednou
    if seterrorhandler and geterrorhandler and not AHAdvisor_prevErrHandler then
      AHAdvisor_prevErrHandler = geterrorhandler()
      seterrorhandler(AHAdvisor_ErrorHandler)
    end
  elseif event == "COMMODITY_PURCHASE_FAILED" then
    pcall(AHAdvisor_Log, "buy-failed", "COMMODITY_PURCHASE_FAILED")
  elseif event == "COMMODITY_PRICE_UNAVAILABLE" then
    pcall(AHAdvisor_Log, "price-unavailable", "COMMODITY_PRICE_UNAVAILABLE")
  elseif event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
    pcall(AHAdvisor_Log, "blocked", event .. " " .. tostring(a1) .. " " .. tostring(a2))
  elseif event == "UI_ERROR_MESSAGE" then
    -- červený text uprostřed obrazovky; mimo aukci jich je moc (boj, dosah) -> jen u aukce
    if state.open then
      local msg = type(a2) == "string" and a2 or a1
      pcall(AHAdvisor_Log, "ui-error", msg, { code = type(a1) == "number" and a1 or nil })
    end
    return true
  elseif event == "AUCTION_HOUSE_SHOW_ERROR" then
    pcall(AHAdvisor_Log, "ah-error", "AUCTION_HOUSE_SHOW_ERROR " .. tostring(a1))
    return true
  end
end

-- chyba Lua: zapsat a předat dál původnímu zpracování (okno chyby / jiný addon zůstává, jak bylo)
function AHAdvisor_ErrorHandler(msg, ...)
  if not AHAdvisor_inErr then
    AHAdvisor_inErr = true
    pcall(function()
      if AHAdvisor_Log("lua", msg) and debugstack then
        DB.errlog[#DB.errlog].stack = tostring(debugstack(3, 12, 0)):sub(1, 1500)
      end
    end)
    AHAdvisor_inErr = nil
  end
  if AHAdvisor_prevErrHandler then return AHAdvisor_prevErrHandler(msg, ...) end
end

-- ===================== obchodník: materiál na recepty (3.12.) =====================
-- U obchodníka: (1) zapamatuje si, které materiály z receptů prodává a za kolik (DB.vendor -> záložka Profese
-- je nebere z aukce a ukáže cenu), (2) panel vedle okna obchodníka: recept postavy, Kolikrát, u každého
-- materiálu „Koupit N“ = jeden klik koupí chybějící kusy JEDNOHO materiálu (nic samo, nic hromadně za tebe).
-- API obchodníka podle klienta Forever: C_MerchantFrame.GetItemInfo (tabulka), jinak klasické GetMerchantItemInfo.
AHAdvisor_Vend = { rows = {}, open = false, items = {} }

function AHAdvisor_VendInfo(i)
  local CM = type(C_MerchantFrame) == "table" and C_MerchantFrame or nil
  if CM and CM.GetItemInfo then
    local ok, t = pcall(CM.GetItemInfo, i)
    if ok and type(t) == "table" then return t.price, t.stackCount, t.numAvailable, t.isPurchasable, t.hasExtendedCost end
  end
  if GetMerchantItemInfo then
    local _, _, price, per, left, purchasable, _, extended = GetMerchantItemInfo(i)
    return price, per, left, purchasable, extended
  end
end

function AHAdvisor_VendItemID(i)
  if GetMerchantItemID then return GetMerchantItemID(i) end
  local link = GetMerchantItemLink and GetMerchantItemLink(i)
  return link and tonumber(link:match("item:(%d+)")) or nil
end

-- materiály ze všech receptů všech postav (co si pamatovat do DB.vendor)
-- materiál z plánů na skill modulu Profese (3.12.: u obchodníka nabízelo jen materiál na už naučené recepty,
-- ne Fine Thread na recepty z plánu): { [id] = { need = celkem na plán, label = "plán LW -> 150" } };
-- počítá se jednou za návštěvu obchodníka (AHAdvisor_VendorScan maže cache)
function AHAdvisor_PlanMats()
  local V = AHAdvisor_Vend
  if V.planMats then return V.planMats end
  local out = {}
  if FHProf_Plan and FHProf_MyProfs and FHProf_Rank and FHProf_Target then
    for _, prof in ipairs(pc(FHProf_MyProfs) or {}) do
      local ok, plan = pcall(function()
        local rank = FHProf_Rank(prof)
        return FHProf_Plan(prof, rank, FHProf_Target(prof))
      end)
      if ok and type(plan) == "table" then
        local label = string.format("plán %s -> %d", PROF_ABBR[prof] or prof, plan.reached or 0)
        for _, m in ipairs(plan.mats or {}) do
          local e = out[m.id]
          if e then e.need = e.need + (m.need or 0) else out[m.id] = { need = m.need or 0, label = label } end
        end
      end
    end
  end
  V.planMats = out
  return out
end

function AHAdvisor_ReagentSet()
  local s = {}
  for id in pairs(AHAdvisor_PlanMats()) do s[id] = true end
  for _, ch in pairs((DB and DB.prof) or {}) do
    for _, p in pairs((type(ch) == "table" and ch.profs) or {}) do
      for _, r in ipairs(p.recipes or {}) do
        for _, g in ipairs(r.reag or {}) do if g.id then s[g.id] = true end end
      end
    end
  end
  return s
end

function AHAdvisor_VendorScan()
  local V = AHAdvisor_Vend
  V.items = {}
  V.planMats = nil   -- plán na skill přepočítat (mezitím mohl stoupnout skill / změnit cíl)
  if not V.open then return end
  local CM = type(C_MerchantFrame) == "table" and C_MerchantFrame or nil
  local num = (GetMerchantNumItems and GetMerchantNumItems()) or (CM and CM.GetNumItems and CM.GetNumItems()) or 0
  local reag = AHAdvisor_ReagentSet()
  local npc = UnitName and UnitName("npc") or nil
  for i = 1, num do
    local id = AHAdvisor_VendItemID(i)
    local price, per, left, purchasable, extended = AHAdvisor_VendInfo(i)
    if id and price and price > 0 and purchasable ~= false and not extended then
      per = math.max(1, per or 1)
      V.items[id] = { i = i, price = price, per = per, left = left or -1,
                      max = (GetMerchantItemMaxStack and GetMerchantItemMaxStack(i)) or 20 }
      -- jen neomezené zboží (nitě, barvy); omezená zásoba (pár kůží za čas) není běžný zdroj -> dál z aukce (3.12.)
      if reag[id] and (left or -1) < 0 then
        DB.vendor = DB.vendor or {}
        DB.vendor[id] = { p = price / per, npc = npc }
        if DB.vendNo then DB.vendNo[id] = nil end
      end
    end
  end
  -- 3.12.: databáze (Questie) tvrdí, že materiál prodává TENHLE obchodník, a on ho nemá (nebo jen pár kusů)
  -- -> zapamatovat; materiál se pak bere z aukce (Lesser Mana Potion „u obchodníka“ byl kec)
  if npc and num > 0 then
    for id in pairs(reag) do
      local m = V.items[id]
      if not (m and m.left < 0) and not (DB.vendor and DB.vendor[id]) and AHAdvisor_VendorWhere(id) == npc then
        DB.vendNo = DB.vendNo or {}
        DB.vendNo[id] = DB.vendNo[id] or {}
        DB.vendNo[id][npc] = m and "omezeně" or "nemá"
      end
    end
  end
end

-- obchodník z databáze to podle tvé návštěvy neprodává (nebo jen pár kusů) – nil = nevíme / prodává
function AHAdvisor_VendorRefuted(id)
  if not (DB and DB.vendNo and DB.vendNo[id]) or (DB.vendor and DB.vendor[id]) then return nil end
  return next(DB.vendNo[id]) ~= nil
end

-- materiály, které tenhle obchodník prodává a TAHLE postava je má v receptech (3.12. v2: seznam materiálů,
-- ne receptů). U každého: na které recepty (nejdřív ty, co dají skill) a kolik je třeba na Kolikrát× toho
-- nejnáročnějšího z nich (recepty se skillem; když jsou všechny šedé, tak ze všech).
local function vendDiff(r) return tonumber(r.diff) or (PROF_DIFF[r.diff] and (PROF_DIFF[r.diff][1] - 1)) or 3 end
function AHAdvisor_VendorMats(qty)
  local V, by, out = AHAdvisor_Vend, {}, {}
  local me = profMe()
  local ch = me and DB.prof and DB.prof[me]
  local pm = AHAdvisor_PlanMats()
  for pname, p in pairs((ch and ch.profs) or {}) do
    for _, r in ipairs(p.recipes or {}) do
      for _, g in ipairs(r.reag or {}) do
        -- nákup plánu poslaný do aukce (fixed) = totéž co plán níž -> neukazovat dvakrát
        local m = g.id and not (r.fixed and pm[g.id]) and V.items[g.id]
        if m then
          local e = by[g.id]
          if not e then
            e = { id = g.id, m = m, uses = {}, best = 9, need = 0, needAll = 0 }
            by[g.id] = e; out[#out + 1] = e
          end
          local d, q = vendDiff(r), (g.q or 1) * (r.fixed and 1 or (qty or 1))
          e.uses[#e.uses + 1] = { r = r, d = d, q = g.q or 1, pname = pname }
          e.best = math.min(e.best, d)
          e.needAll = math.max(e.needAll, q)
          if d < 3 then e.need = math.max(e.need, q) end
        end
      end
    end
  end
  -- plán na skill (modul Profese): materiál na celý plán, oranžově (jistě skill); recept ještě umět nemusíš
  for id, pm in pairs(AHAdvisor_PlanMats()) do
    local m = V.items[id]
    if m and pm.need > 0 then
      local e = by[id]
      if not e then
        e = { id = id, m = m, uses = {}, best = 9, need = 0, needAll = 0 }
        by[id] = e; out[#out + 1] = e
      end
      e.uses[#e.uses + 1] = { r = { name = pm.label }, d = 0, q = pm.need, plan = true }
      e.best = 0
      e.need = math.max(e.need, pm.need)
    end
  end
  for _, e in ipairs(out) do
    if e.need == 0 then e.need = e.needAll end
    table.sort(e.uses, function(a, b) if a.d ~= b.d then return a.d < b.d end return (a.r.name or "") < (b.r.name or "") end)
  end
  table.sort(out, function(a, b)
    if a.best ~= b.best then return a.best < b.best end
    return AHAdvisor_ProfItemName(a.id) < AHAdvisor_ProfItemName(b.id)
  end)
  return out
end

-- koupit `need` kusů jednoho materiálu (jen u otevřeného obchodníka; nejvýš kolik prodává a na kolik máš)
function AHAdvisor_VendorBuy(id, need)
  local V = AHAdvisor_Vend
  local m = V.items[id]
  local CM = type(C_MerchantFrame) == "table" and C_MerchantFrame or nil
  local buy = BuyMerchantItem or (CM and CM.BuyItem) or nil
  if not (V.open and m and need and need > 0 and buy) then return 0 end
  local n = math.ceil(need / m.per)                       -- počet nákupů (balení po m.per kusech)
  if m.left and m.left >= 0 then n = math.min(n, m.left) end
  n = math.min(n, math.floor((GetMoney and GetMoney() or 0) / m.price))
  if n <= 0 then return 0 end
  if m.per > 1 then
    for _ = 1, n do buy(m.i, 1) end
  else
    local k, stack = n, math.max(1, m.max or 1)
    while k > 0 do local q = math.min(k, stack); buy(m.i, q); k = k - q end
  end
  return n * m.per
end

local VEND_W, VEND_ROW, VEND_N = 440, 52, 7
function AHAdvisor_VendorBuild()
  local V = AHAdvisor_Vend
  if V.frame or not MerchantFrame then return end
  local f = CreateFrame("Frame", "AHAdvisorVendor", MerchantFrame)
  f:SetSize(VEND_W, 120 + VEND_N * VEND_ROW)
  f:SetPoint("TOPLEFT", MerchantFrame, "TOPRIGHT", 6, 0)
  f:SetClampedToScreen(true)
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0, 0, 0, 0.85)
  V.title = f:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  V.title:SetPoint("TOPLEFT", 36, -10)
  V.title:SetText(tx("Materiál na tvé recepty"))
  if FH.ShotButton then FH.ShotButton(f, 8, -8) end
  local function btn(label, w, h, fn)
    local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    b:SetSize(w, h)
    b:SetText(tx(label))
    pcall(b.SetNormalFontObject, b, "FHFontNormalLarge")
    b:SetScript("OnClick", fn)
    return b
  end
  V.hide = btn("Skrýt", 70, 28, function() V.hidden = true; f:Hide() end)
  V.hide:SetPoint("TOPRIGHT", -6, -6)
  V.qtyBtn = btn("1x", 60, 28, function()
    local u = AHAdvisor_ProfState()
    local q = PROF_QTY[1]
    for i, v in ipairs(PROF_QTY) do if v == u.qty then q = PROF_QTY[i % #PROF_QTY + 1] end end
    u.qty = q
    AHAdvisor_VendorDraw()
  end)
  V.qtyBtn:SetPoint("RIGHT", V.hide, "LEFT", -6, 0)
  -- velikost (3.12.: na Decku nečitelné): 1,0× / 1,3× / 1,6× dokola, pamatuje se v AHAdvisorDB.vendScale
  V.size = btn("1.3x", 56, 28, function()
    local cur, nxt = AHAdvisor_VendorScale(), VEND_SCALES[1]
    for i, s in ipairs(VEND_SCALES) do if s == cur then nxt = VEND_SCALES[i % #VEND_SCALES + 1] end end
    DB.vendScale = nxt
    AHAdvisor_VendorApplyScale()
  end)
  V.size:SetPoint("RIGHT", V.qtyBtn, "LEFT", -6, 0)
  for i = 1, VEND_N do
    local r = {}
    local y = -44 - (i - 1) * VEND_ROW
    r.name = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    r.name:SetPoint("TOPLEFT", 12, y)
    r.name:SetWidth(VEND_W - 160); r.name:SetJustifyH("LEFT")
    pcall(r.name.SetWordWrap, r.name, false)
    r.info = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    r.info:SetPoint("TOPLEFT", 12, y - 20)
    r.info:SetWidth(VEND_W - 160); r.info:SetJustifyH("LEFT")
    pcall(r.info.SetWordWrap, r.info, false)
    r.buy = btn("Koupit", 136, 38, function(self)
      if self.id and self.need then AHAdvisor_VendorBuy(self.id, self.need) end
    end)
    r.buy:SetPoint("TOPRIGHT", -8, y + 2)
    V.rows[i] = r
  end
  V.prev = btn("<", 44, 30, function() AHAdvisor_VendorStep(-1) end)
  V.prev:SetPoint("BOTTOMLEFT", 8, 44)
  V.next = btn(">", 44, 30, function() AHAdvisor_VendorStep(1) end)
  V.next:SetPoint("LEFT", V.prev, "RIGHT", 6, 0)
  V.page = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  V.page:SetPoint("LEFT", V.next, "RIGHT", 8, 0)
  V.note = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  V.note:SetPoint("BOTTOMLEFT", 10, 8)
  V.note:SetWidth(VEND_W - 20); V.note:SetJustifyH("LEFT")
  V.frame = f
  AHAdvisor_VendorApplyScale()
end

VEND_SCALES = { 1.0, 1.3, 1.6 }
function AHAdvisor_VendorScale() return (DB and DB.vendScale) or 1.3 end
function AHAdvisor_VendorApplyScale()
  local V = AHAdvisor_Vend
  if not V.frame then return end
  V.frame:SetScale(AHAdvisor_VendorScale())
  V.size:SetText(tx(string.format("%.1fx", AHAdvisor_VendorScale())))
end

-- stránkování seznamu materiálů (víc než VEND_N)
function AHAdvisor_VendorStep(d)
  local V = AHAdvisor_Vend
  local n = #AHAdvisor_VendorMats(1)
  local pages = math.max(1, math.ceil(n / VEND_N))
  V.pageNo = ((V.pageNo or 1) - 1 + d) % pages + 1
  AHAdvisor_VendorDraw()
end

local VEND_DIFF = { [0] = "|cffff8040", [1] = "|cffffff00", [2] = "|cff40c040", [3] = "|cff808080" }
function AHAdvisor_VendorDraw()
  local V = AHAdvisor_Vend
  if not (V.frame and V.open) then return end
  local u = AHAdvisor_ProfState()
  local qty = u.qty or 1
  local list = AHAdvisor_VendorMats(qty)
  if #list == 0 or V.hidden then V.frame:Hide(); AHAdvisor_VendAnchor(); return end
  V.frame:Show()
  AHAdvisor_VendAnchor()
  V.qtyBtn:SetText(tx(qty .. "x"))
  local pages = math.max(1, math.ceil(#list / VEND_N))
  V.pageNo = math.min(V.pageNo or 1, pages)
  V.prev:SetShown(pages > 1); V.next:SetShown(pages > 1)
  V.page:SetText(pages > 1 and tx(string.format("strana %d/%d", V.pageNo, pages)) or "")
  local bag = profBag()
  for i = 1, VEND_N do
    local row, e = V.rows[i], list[(V.pageNo - 1) * VEND_N + i]
    if e then
      local m, have = e.m, bag[e.id] or 0
      local miss = math.max(0, e.need - have)
      row.name:SetText(tx(string.format("%s%s|r  |cff888888%s/ks · máš %d|r", VEND_DIFF[e.best] or "|cffffffff",
        AHAdvisor_ProfItemName(e.id), coins(m.price / m.per), have)))
      -- na co: recepty barvou obtížnosti (oranžová = jistě skill), počet kusů na 1 výrobu
      local names = {}
      for k, us in ipairs(e.uses) do
        if k > 3 then names[#names + 1] = string.format("|cff888888+%d|r", #e.uses - 3); break end
        names[#names + 1] = string.format("%s%s|r%s", VEND_DIFF[us.d] or "|cffffffff", us.r.name or "?",
          us.plan and (" |cff888888celkem " .. us.q .. "|r") or (us.q > 1 and (" |cff888888" .. us.q .. "x|r") or ""))
      end
      row.info:SetText(tx("na: " .. table.concat(names, ", ")))
      row.name:Show(); row.info:Show()
      -- chybí na Kolikrát× -> koupit chybějící; jinak koupit stack do zásoby
      local stack = math.max(1, m.max or 20)
      row.buy.id = e.id
      row.buy.need = miss > 0 and miss or stack
      row.buy:SetText(tx(miss > 0 and ("Koupit " .. miss) or ("+ stack " .. stack)))
      row.buy:Show()
    else
      row.name:Hide(); row.info:Hide(); row.buy:Hide()
    end
  end
  V.note:SetText(tx(string.format("Koupit = co chybí na %dx nejnáročnějšího receptu (Kolikrát vpravo nahoře), "
    .. "jinak + stack do zásoby. Oranžová = jistě skill.", qty)))
end

-- nákup u obchodníka (tlačítkem v panelu i v okně obchodníka) -> do deníku jako „vbuy“ (cena za kus), aby prodej
-- věděl, za kolik to bylo. Jen itemy, které addon obchoduje (Data.lua) nebo materiál z receptů – ne jídlo apod.
-- Nákupní cena ze seznamu obchodníka (V.items), ne z peněz: hookuje se po zavolání, nákup ještě nemusí projít.
function AHAdvisor_VendorRecordBuy(i, q)
  local V = AHAdvisor_Vend
  if not V.open then return end
  local id = AHAdvisor_VendItemID(i)
  local m = id and V.items[id]
  if not m then return end
  if not (item(id) or AHAdvisor_ReagentSet()[id]) then return end
  local n = math.max(1, tonumber(q) or 1)
  if m.per > 1 then n = n * m.per end            -- balení: q = počet balení
  local unit = m.price / m.per
  local last = DB.ledger and DB.ledger[#DB.ledger]
  -- víc stacků jedním klikem = víc volání hned po sobě -> jeden záznam
  if last and last.kind == "vbuy" and last.itemID == id and last.unit == unit and last.t == date("%Y-%m-%d %H:%M") then
    last.qty = (last.qty or 0) + n
  else
    ledgerAdd("vbuy", id, n, unit)
  end
end

function AHAdvisor_HookVendorBuy()
  if AHAdvisor_Vend.hooked or not hooksecurefunc then return end
  local V = AHAdvisor_Vend
  V.hooked = true
  -- moderní klient může mít obojí: BuyMerchantItem jako obal, který volá C_MerchantFrame.BuyItem. Háček na
  -- vnitřní běží dřív (hooksecurefunc = po původní funkci) -> označí; vnější ve stejném okamžiku pak nepočítá
  local CM = type(C_MerchantFrame) == "table" and C_MerchantFrame or nil
  local now = function() return GetTime and GetTime() or 0 end
  if CM and CM.BuyItem then
    pcall(hooksecurefunc, CM, "BuyItem", function(i, q)
      V.innerAt = now(); pcall(AHAdvisor_VendorRecordBuy, i, q)
    end)
  end
  if BuyMerchantItem then
    pcall(hooksecurefunc, "BuyMerchantItem", function(i, q)
      if V.innerAt and V.innerAt == now() then V.innerAt = nil; return end
      pcall(AHAdvisor_VendorRecordBuy, i, q)
    end)
  end
end

function AHAdvisor_VendorEvent(event)
  local V = AHAdvisor_Vend
  if event == "MERCHANT_SHOW" then
    V.open, V.hidden = true, nil
    AHAdvisor_HookVendorBuy()
    AHAdvisor_VendorScan()
    AHAdvisor_VendorBuild()
    AHAdvisor_VendorDraw()
    AHAdvisor_VSell.armed, AHAdvisor_VSell.running, AHAdvisor_VSell.hidden = nil, nil, nil
    pcall(AHAdvisor_VSellDraw)
    AHAdvisor_VFav.armed, AHAdvisor_VFav.running, AHAdvisor_VFav.hidden = nil, nil, nil
    pcall(AHAdvisor_FavorScan)   -- kolik Favoru máš teď
    pcall(AHAdvisor_VFavDraw)
  elseif event == "MERCHANT_UPDATE" then
    if not V.open then return end
    AHAdvisor_VendorScan()
    AHAdvisor_VendorDraw()
    pcall(AHAdvisor_VFavDraw)
  elseif event == "MERCHANT_CLOSED" then
    V.open, V.items = false, {}
    if V.frame then V.frame:Hide() end
    AHAdvisor_VSell.running, AHAdvisor_VSell.armed = nil, nil   -- zavřený obchodník = hned stop (jinak by se věc POUŽILA)
    if AHAdvisor_VSell.frame then AHAdvisor_VSell.frame:Hide() end
    AHAdvisor_VFav.running, AHAdvisor_VFav.armed = nil, nil
    if AHAdvisor_VFav.frame then AHAdvisor_VFav.frame:Hide() end
  elseif event == "BAG_UPDATE_DELAYED" then
    if V.open then AHAdvisor_VendorDraw(); pcall(AHAdvisor_VSellDraw); pcall(AHAdvisor_VFavDraw) end   -- koupené kusy -> přepočítat „chybí“
  end
end

-- ===== prodej obchodníkovi (4.12.) =====
-- U obchodníka panel s věcmi z bagů, které je výhodnější prodat jemu než vystavit (AHAdvisor_VendorBetter)
-- + šedé (jen pro obchodníka). Na postavu vázané, materiál na recepty a věci bez známé ceny aukce ne.
-- Klik na řádek = nechat si (neprodat). „Prodat vše“ -> 2. klik POTVRDIT -> postupně stack po stacku
-- (jako Vybrat vše v poště), jen dokud je okno obchodníka otevřené; klik během prodeje = stop.
AHAdvisor_VSell = { rows = {}, skip = {} }

function AHAdvisor_VSellList()
  local byId, out = {}, {}
  local reag = AHAdvisor_ReagentSet and AHAdvisor_ReagentSet() or {}
  for bag = 0, lastBag() do
    for slot = 1, (numSlots(bag) or 0) do
      local id = slotItemID(bag, slot)
      if id and byId[id] ~= false then
        local e = byId[id]
        if not e then
          local name, _, quality, _, _, _, _, _, _, _, vendor = GetItemInfo(id)
          if name and type(vendor) == "number" and vendor > 0 then
            e = { id = id, name = name, q = quality, vendor = vendor, n = 0, slots = {} }
            byId[id] = e
          else
            byId[id] = false
          end
        end
        if e then
          local info = C_Container and C_Container.GetContainerItemInfo and C_Container.GetContainerItemInfo(bag, slot)
          if type(info) == "table" and info.isBound then e.bound = true end
          e.n = e.n + (slotCount(bag, slot) or 1)
          e.slots[#e.slots + 1] = { bag, slot }
        end
      end
    end
  end
  for id, e in pairs(byId) do
    if e then
      local ok
      if e.q == 0 then
        ok = true   -- šedé: na aukci nepatří
      elseif not e.bound and not reag[id] then
        local it = item(id) or AHAdvisor_BagOnly(id)
        local m = state.market[id]
        if it and not (it.bagOnly and (it.sellTarget or 0) <= 0 and not (m and m.min)) then
          local dur = sellDuration(it)
          local price = plannedSellPrice(id)
          if price and price > 0 then
            local s, d = AHAdvisor_SellChance(id, price, dur)
            local better, _, net = AHAdvisor_VendorBetter(id, price, AHAdvisor_Deposit(id, dur, e.n) / math.max(1, e.n), s, d)
            ok, e.ah = better, net
          end
        end
      end
      if ok then out[#out + 1] = e end
    end
  end
  table.sort(out, function(a, b)
    if a.vendor * a.n ~= b.vendor * b.n then return a.vendor * a.n > b.vendor * b.n end
    return a.id < b.id
  end)
  return out
end

function AHAdvisor_VSellBuild()
  local S = AHAdvisor_VSell
  if S.frame or not MerchantFrame then return end
  local f = CreateFrame("Frame", "AHAdvisorVendorSell", MerchantFrame)
  f:SetSize(440, 150 + 8 * 40)
  f:SetClampedToScreen(true)
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0, 0, 0, 0.85)
  S.title = f:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  S.title:SetPoint("TOPLEFT", 36, -10)
  S.title:SetText(tx("Prodat obchodníkovi"))
  if FH.ShotButton then FH.ShotButton(f, 8, -8) end
  S.hide = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  S.hide:SetSize(70, 28); S.hide:SetPoint("TOPRIGHT", -6, -6); S.hide:SetText(tx("Skrýt"))
  S.hide:SetScript("OnClick", function() S.hidden, S.running, S.armed = true, nil, nil; f:Hide() end)
  S.sub = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  S.sub:SetPoint("TOPLEFT", 10, -36); S.sub:SetWidth(420); S.sub:SetJustifyH("LEFT")
  for i = 1, 8 do
    local b = CreateFrame("Button", nil, f)
    b:SetSize(420, 38)
    b:SetPoint("TOPLEFT", 10, -60 - (i - 1) * 40)
    local hl = b:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.08)
    b.name = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    b.name:SetPoint("TOPLEFT", 2, -2); b.name:SetWidth(290); b.name:SetJustifyH("LEFT")
    pcall(b.name.SetWordWrap, b.name, false)
    b.info = b:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
    b.info:SetPoint("TOPLEFT", 2, -20); b.info:SetWidth(290); b.info:SetJustifyH("LEFT")
    b.gold = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    b.gold:SetPoint("TOPRIGHT", -2, -2); b.gold:SetWidth(126); b.gold:SetJustifyH("RIGHT")
    b:SetScript("OnClick", function(self)
      if not self.id or S.running then return end
      S.skip[self.id] = not S.skip[self.id] or nil
      S.armed = nil
      AHAdvisor_VSellDraw()
    end)
    S.rows[i] = b
  end
  S.more = f:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
  S.more:SetPoint("TOPLEFT", 12, -60 - 8 * 40)
  S.go = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  S.go:SetSize(420, 44); S.go:SetPoint("BOTTOM", 0, 10)
  pcall(S.go.SetNormalFontObject, S.go, "FHFontNormalLarge")
  S.go:SetScript("OnClick", function() AHAdvisor_VSellClick() end)
  S.frame = f
end

function AHAdvisor_VSellDraw()
  local S, V = AHAdvisor_VSell, AHAdvisor_Vend
  if not V.open or S.hidden then if S.frame then S.frame:Hide() end return end
  if not S.running then S.list = AHAdvisor_VSellList() end
  local list = S.list or {}
  if #list == 0 and not S.running then if S.frame then S.frame:Hide() end return end
  AHAdvisor_VSellBuild()
  local f = S.frame
  if not f then return end
  f:SetScale(AHAdvisor_VendorScale())
  f:Show()
  AHAdvisor_VendAnchor()
  local total, n = 0, 0
  for _, e in ipairs(list) do
    if not S.skip[e.id] then total = total + e.vendor * e.n; n = n + 1 end
  end
  S.sub:SetText(tx("Výhodnější u obchodníka než na aukci (šedé vždy). Klik na řádek = nechat si."))
  for i, b in ipairs(S.rows) do
    local e = list[i]
    if e then
      local keep = S.skip[e.id]
      b.id = e.id
      b.name:SetText(tx(string.format("%s%s|r  |cffaaaaaa%d ks|r", keep and "|cff777777" or qualityColor(e.id), e.name, e.n)))
      b.info:SetText(tx(keep and "|cff777777nechat si (klik = prodat)|r"
        or (e.q == 0 and "|cff888888šedé – jen pro obchodníka|r")
        or string.format("|cff888888obchodník %s/ks · aukce čistě ~%s/ks|r", coins(e.vendor), coins(math.max(0, math.floor(e.ah or 0))))))
      b.gold:SetText(keep and "|cff777777-|r" or coins(e.vendor * e.n))
      b:Show()
    else
      b.id = nil
      b:Hide()
    end
  end
  S.more:SetText(#list > 8 and tx(string.format("+ %d dalších (prodají se taky)", #list - 8)) or "")
  if S.running then
    S.go:SetText(tx(string.format("Prodávám… zbývá %d – klik = stop", #(S.queue or {}))))
  elseif S.armed then
    S.go:SetText(tx(string.format("|cffffd200POTVRDIT: prodat %d druhů za %s|r", n, coins(total))))
  else
    S.go:SetText(tx(string.format("Prodat vše: %s", coins(total))))
  end
  S.go:SetEnabled(S.running or n > 0)
end

-- 1. klik = POTVRDIT, 2. klik = prodávat (stack po stacku), během prodeje klik = stop
function AHAdvisor_VSellClick()
  local S = AHAdvisor_VSell
  if S.running then S.running = nil; AHAdvisor_VSellDraw() return end
  if not S.armed then S.armed = true; AHAdvisor_VSellDraw() return end
  S.armed = nil
  local q = {}
  for _, e in ipairs(S.list or {}) do
    if not S.skip[e.id] then
      for _, s in ipairs(e.slots) do q[#q + 1] = { e.id, s[1], s[2] } end
    end
  end
  S.queue, S.running = q, true
  AHAdvisor_VSellStep()
end

function AHAdvisor_VSellStep()
  local S, V = AHAdvisor_VSell, AHAdvisor_Vend
  if not S.running then return end
  local x = S.queue and table.remove(S.queue, 1)
  -- obchodník musí být pořád otevřený: jinak by „použít“ věc nasadilo / snědlo místo prodeje
  if not x or not V.open or not (MerchantFrame and MerchantFrame:IsShown()) then
    S.running, S.queue = nil, nil
    AHAdvisor_VSellDraw()
    return
  end
  if slotItemID(x[2], x[3]) == x[1] then   -- ve slotu je pořád ta věc
    local use = (C_Container and C_Container.UseContainerItem) or UseContainerItem
    if use then pcall(use, x[2], x[3]) end
  end
  AHAdvisor_VSellDraw()
  if C_Timer and C_Timer.After then C_Timer.After(0.25, AHAdvisor_VSellStep) end
end

-- panely u obchodníka vedle sebe (zleva): recepty za Favor, materiál na recepty, prodej
function AHAdvisor_VendAnchor()
  local prev = MerchantFrame
  for _, f in ipairs({ AHAdvisor_VFav.frame, AHAdvisor_Vend.frame, AHAdvisor_VSell.frame }) do
    if f and f:IsShown() then
      f:ClearAllPoints()
      f:SetPoint("TOPLEFT", prev, "TOPRIGHT", 6, 0)
      prev = f
    end
  end
end

-- ===== recepty za Favor u obchodníka (4.12.) =====
-- Recepty označené v aukci (Profese -> „za Favor“ -> [x] Chci, DB.favorPick) se u obchodníka, který je prodává
-- (Alliance: Daniel Stitchsong, Redridge), ukážou s rekapitulací (Favor, stříbro, co máš). „Koupit vše“ ->
-- 2. klik POTVRDIT -> postupně po jednom receptu, jen dokud je okno obchodníka otevřené; klik během nákupu = stop.
-- Koupí jen to, na co máš Favor (podle hry) a co ještě nemáš v bagu ani neumíš.
AHAdvisor_VFav = { rows = {}, bought = {} }

-- cena položky obchodníka v Merchant's Favor (z hry), jinak nil
function AHAdvisor_VFavCost(i)
  if not (GetMerchantItemCostInfo and GetMerchantItemCostItem) then return nil end
  for k = 1, (pc(GetMerchantItemCostInfo, i) or 0) do
    local _, val, link, name = pc(GetMerchantItemCostItem, i, k)
    if name == "Merchant's Favor" or (type(link) == "string" and link:find("Merchant's Favor", 1, true)) then return val end
  end
end

function AHAdvisor_VFavKnown(me, fr, i)
  -- tooltip zboží obchodníka: „Already known“ (naučeno, i když okno profese od té doby nebylo otevřené)
  local TI = type(C_TooltipInfo) == "table" and C_TooltipInfo or nil
  local data = i and TI and TI.GetMerchantItem and pc(TI.GetMerchantItem, i)
  local known = ITEM_SPELL_KNOWN or "Already known"
  for _, ln in ipairs((type(data) == "table" and data.lines) or {}) do
    if ln.leftText == known then return true end
  end
  local p = DB.prof and DB.prof[me] and DB.prof[me].profs and DB.prof[me].profs[fr.prof]
  for _, r in ipairs((p and p.recipes) or {}) do if r.name == fr.name then return true end end
end

-- označené recepty, které tenhle obchodník prodává: { fr, i, fav, price, ok, state = "buy" / "bag" / "known" / "rep" / "favor" }
function AHAdvisor_VFavList()
  local me = profMe()
  local picks = me and DB.favorPick and DB.favorPick[me]
  if not (picks and next(picks) and DATA.favor and DATA.favor.recipes) then return {}, 0 end
  local byRi = {}
  for _, fr in ipairs(DATA.favor.recipes) do if picks[fr.name] and fr.ri then byRi[fr.ri] = fr end end
  local CM = type(C_MerchantFrame) == "table" and C_MerchantFrame or nil
  local num = (GetMerchantNumItems and GetMerchantNumItems()) or (CM and CM.GetNumItems and CM.GetNumItems()) or 0
  local out = {}
  local f = DB.favor and DB.favor[me]
  local left = f and f.n   -- Favor, který zbývá po receptech výš v seznamu
  for i = 1, num do
    local id = AHAdvisor_VendItemID(i)
    local fr = id and byRi[id]
    if fr then
      local price, _, _, purchasable = AHAdvisor_VendInfo(i)
      local e = { fr = fr, i = i, id = id, fav = AHAdvisor_VFavCost(i) or fr.cost, price = price or 0 }
      local bt = AHAdvisor_VFav.bought[id]
      if AHAdvisor_VFavKnown(me, fr, i) then e.state = "known"
      elseif (AHAdvisor_ItemCount(id, true) or 0) > 0 or (bt and GetTime() - bt < 15) then e.state = "bag"
      elseif purchasable == false then e.state = "rep"
      elseif left and left < e.fav then e.state = "favor"
      else
        e.state = "buy"
        if left then left = left - e.fav end
      end
      out[#out + 1] = e
    end
  end
  table.sort(out, function(a, b) return (a.fr.skill or 0) < (b.fr.skill or 0) end)
  return out, f and f.n
end

function AHAdvisor_VFavBuild()
  local S = AHAdvisor_VFav
  if S.frame or not MerchantFrame then return end
  local f = CreateFrame("Frame", "AHAdvisorVendorFavor", MerchantFrame)
  f:SetSize(440, 170 + 8 * 40)
  f:SetClampedToScreen(true)
  local bg = f:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  bg:SetColorTexture(0, 0, 0, 0.85)
  S.title = f:CreateFontString(nil, "OVERLAY", "FHFontNormalLarge")
  S.title:SetPoint("TOPLEFT", 36, -10)
  S.title:SetText(tx("Recepty za Favor z tvého plánu"))
  if FH.ShotButton then FH.ShotButton(f, 8, -8) end
  S.hide = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  S.hide:SetSize(70, 28); S.hide:SetPoint("TOPRIGHT", -6, -6); S.hide:SetText(tx("Skrýt"))
  S.hide:SetScript("OnClick", function() S.hidden, S.running, S.armed = true, nil, nil; f:Hide(); AHAdvisor_VendAnchor() end)
  S.sub = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  S.sub:SetPoint("TOPLEFT", 10, -36); S.sub:SetWidth(420); S.sub:SetJustifyH("LEFT")
  for i = 1, 8 do
    local b = CreateFrame("Frame", nil, f)
    b:SetSize(420, 38)
    b:SetPoint("TOPLEFT", 10, -60 - (i - 1) * 40)
    b.name = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    b.name:SetPoint("TOPLEFT", 2, -2); b.name:SetWidth(300); b.name:SetJustifyH("LEFT")
    pcall(b.name.SetWordWrap, b.name, false)
    b.info = b:CreateFontString(nil, "OVERLAY", "FHFontHighlightSmall")
    b.info:SetPoint("TOPLEFT", 2, -20); b.info:SetWidth(300); b.info:SetJustifyH("LEFT")
    b.cost = b:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
    b.cost:SetPoint("TOPRIGHT", -2, -2); b.cost:SetWidth(116); b.cost:SetJustifyH("RIGHT")
    S.rows[i] = b
  end
  S.sum = f:CreateFontString(nil, "OVERLAY", "FHFontHighlight")
  S.sum:SetPoint("BOTTOMLEFT", 12, 62); S.sum:SetWidth(416); S.sum:SetJustifyH("LEFT")
  S.go = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  S.go:SetSize(420, 44); S.go:SetPoint("BOTTOM", 0, 10)
  pcall(S.go.SetNormalFontObject, S.go, "FHFontNormalLarge")
  S.go:SetScript("OnClick", function() AHAdvisor_VFavClick() end)
  S.frame = f
end

AHAdvisor_VFAV_STATE = {   -- globální: hlavní blok má limit 200 lokálních proměnných
  buy = "|cff40ff40koupí se|r", bag = "|cff888888už máš v bagu – použij ho (naučí)|r", known = "|cff888888už umíš|r",
  rep = "|cffff6060obchodník ti ho neprodá (reputace?)|r", favor = "|cffff6060nestačí Favor|r",
}
function AHAdvisor_VFavDraw()
  local S, V = AHAdvisor_VFav, AHAdvisor_Vend
  if not V.open or S.hidden then if S.frame then S.frame:Hide() end AHAdvisor_VendAnchor() return end
  local list, have = AHAdvisor_VFavList()
  if not S.running then S.list = list end
  if #list == 0 and not S.running then if S.frame then S.frame:Hide() end AHAdvisor_VendAnchor() return end
  AHAdvisor_VFavBuild()
  local f = S.frame
  if not f then return end
  f:SetScale(AHAdvisor_VendorScale())
  f:Show()
  local n, fav, money = 0, 0, 0
  for _, e in ipairs(list) do
    if e.state == "buy" then n, fav, money = n + 1, fav + e.fav, money + e.price end
  end
  S.sub:SetText(tx("Označené v aukci (Profese -> za Favor -> [x] Chci), které tenhle obchodník prodává."))
  for i, b in ipairs(S.rows) do
    local e = list[i]
    if e then
      b.name:SetText(tx(string.format("%s%s|r  |cff888888%s, skill %d|r", e.state == "buy" and qualityColor(e.id) or "|cff777777",
        e.fr.name, e.fr.prof, e.fr.skill or 0)))
      b.info:SetText(tx(AHAdvisor_VFAV_STATE[e.state] or ""))
      b.cost:SetText(tx(string.format("%d Favor%s", e.fav, e.price > 0 and (" + " .. coins(e.price)) or "")))
      b:Show()
    else
      b:Hide()
    end
  end
  S.sum:SetText(tx(string.format("Celkem: |cffffffff%d receptů za %d Favor%s|r  ·  máš %s Favor, po nákupu %s",
    n, fav, money > 0 and (" + " .. coins(money)) or "", have and tostring(have) or "?",
    have and tostring(have - fav) or "?")))
  if S.running then
    S.go:SetText(tx(string.format("Kupuji… zbývá %d – klik = stop", #(S.queue or {}))))
  elseif S.armed then
    S.go:SetText(tx(string.format("|cffffd200POTVRDIT: koupit %d receptů za %d Favor|r", n, fav)))
  else
    S.go:SetText(tx(n > 0 and string.format("Koupit vše: %d receptů (%d Favor)", n, fav) or "Není co koupit"))
  end
  S.go:SetEnabled(S.running or n > 0)
  AHAdvisor_VendAnchor()
end

-- 1. klik = POTVRDIT, 2. klik = kupovat (po jednom receptu), během nákupu klik = stop
function AHAdvisor_VFavClick()
  local S = AHAdvisor_VFav
  if S.running then S.running = nil; AHAdvisor_VFavDraw() return end
  if not S.armed then S.armed = true; AHAdvisor_VFavDraw() return end
  S.armed = nil
  local q = {}
  for _, e in ipairs(S.list or {}) do if e.state == "buy" then q[#q + 1] = e.id end end
  S.queue, S.running = q, true
  AHAdvisor_VFavStep()
end

function AHAdvisor_VFavStep()
  local S, V = AHAdvisor_VFav, AHAdvisor_Vend
  if not S.running then return end
  local id = S.queue and table.remove(S.queue, 1)
  if not id or not V.open or not (MerchantFrame and MerchantFrame:IsShown()) then
    S.running, S.queue = nil, nil
    AHAdvisor_VFavDraw()
    return
  end
  -- pozice v seznamu obchodníka se po nákupu může posunout -> hledat podle ID znovu
  local CM = type(C_MerchantFrame) == "table" and C_MerchantFrame or nil
  local buy = BuyMerchantItem or (CM and CM.BuyItem) or nil
  local num = (GetMerchantNumItems and GetMerchantNumItems()) or (CM and CM.GetNumItems and CM.GetNumItems()) or 0
  for i = 1, num do
    if AHAdvisor_VendItemID(i) == id then
      -- ne podruhé, ani když bag nový kus ještě neohlásil (15 s po nákupu se bere jako „v bagu“)
      local bt = S.bought[id]
      if buy and (AHAdvisor_ItemCount(id, true) or 0) == 0 and not (bt and GetTime() - bt < 15) then
        S.bought[id] = GetTime()
        pcall(buy, i, 1)
      end
      break
    end
  end
  AHAdvisor_VFavDraw()
  if C_Timer and C_Timer.After then C_Timer.After(0.6, AHAdvisor_VFavStep) end
end

