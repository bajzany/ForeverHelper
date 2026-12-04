-- ForeverHelper – Pošta (3.12.2026): panel vedle poštovní schránky.
--   * Komu: tvoje ostatní postavy (stejný realm a frakce) – jméno se vyplní samo. Jména VLASTNÍCH postav se
--     ukládají jen kvůli poště (FHMailDB.chars, zapíše se při přihlášení té postavy; uživatel povolil 3.12.).
--   * Zlato: 10g / 50g / 100g / vše kromě 1g -> vyplní částku, příjemce a předmět.
--   * Nakoupené na plán: přiloží materiál z plánu profese příjemce (AHAdvisorDB.prof[GUID]["<profese> -> plan"],
--     modul Profese) – celé stacky z bagu, až 12 příloh na dopis.
--   * Došlá pošta: „Vybrat vše“ – postupně vezme zlato a předměty (bez dobírky), jako addon Postal.
-- Odeslání dopisu vždy potvrzuješ ty tlačítkem Send ve hře – addon nic neodešle sám.

local tx, pc, money = FH.tx, FH.pc, FH.money
local M = {}
FHMail = M   -- pro testy a /dump

local DB
-- 4.12.: bez vlastního zvětšení (1,3× / 1,6× / 2× zrušeno) – velikost řídí Obecné > Velikost zobrazení;
-- šířka 400 ≈ dřívějších 260 × 1,6
local W = 400
local GOLD_W = math.floor((W - 20 - 4 * 4) / 5)   -- 4 částky + „vše“ vedle sebe
local MAXSEND = 12           -- příloh na jeden dopis
local POSTAGE = 30           -- poštovné (měď) za dopis
local QUICK = { 100000, 500000, 1000000 }   -- 10g, 50g, 100g
M.STEP = 0.5                 -- Vybrat vše: pauza mezi kroky (s), než hra poštu obnoví

local function me() return pc(UnitGUID, "player") end
local function realm() return pc(GetRealmName) or "?" end
local function P(s) if DEFAULT_CHAT_FRAME then DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99ForeverHelper|r: " .. tx(s)) end end

-- ===== moje postavy =====
function M.Remember()
  local g = me()
  local name = pc(UnitName, "player")
  if not (g and name) or name == UNKNOWNOBJECT then return end
  local _, cls = pc(UnitClass, "player")
  local c = DB.chars[g] or {}
  DB.chars[g] = c
  c.name, c.realm, c.faction, c.class, c.level = name, realm(), pc(UnitFactionGroup, "player"), cls, pc(UnitLevel, "player")
  -- celé jméno už zná OneForAll (stejný zdroj: guilda / ozvěna chatu)
  local ofa = type(OneForAllCharDB) == "table" and OneForAllCharDB.fullName
  if type(ofa) == "string" then M.LearnFull(g, ofa) end
end

-- ===== celé jméno (3.12.: na Forever má postava jméno + příjmení, UnitName dá jen křestní „Jméno“; pošta
-- potřebuje celé). Zdroje: seznam guildy podle GUID, ozvěna vlastní zprávy v chatu (nese GUID odesílatele),
-- dopis, který jsi odeslal s ručně dopsaným jménem, OneForAll. =====
local function bare(n) return n and ((n:match("^(.-)%-[^%-%s]+$") or n):gsub("^%s+", ""):gsub("%s+$", "")) or nil end
function M.LearnFull(guid, full)
  full = bare(full)
  local c = guid and DB and DB.chars[guid]
  if not (c and full and full ~= "") then return false end
  -- musí začínat křestním jménem té postavy (ochrana proti cizímu jménu)
  if c.name and full:sub(1, #c.name) ~= c.name then return false end
  if c.full ~= full then c.full = full; M.Refresh() end
  return true
end
function M.Name(c) return c.full or c.name end

-- jiná jména z API (kdyby klient Forever někde dával celé): UnitPVPName (s titulem), GetUnitName, UnitFullName
function M.ProbeAPI()
  local g = me()
  local c = g and DB.chars[g]
  if not (c and c.name) or c.full then return end
  local cands = { pc(GetUnitName, "player", true), pc(UnitFullName, "player"), pc(UnitPVPName, "player") }
  for _, n in pairs(cands) do
    if type(n) == "string" then
      local s, e = n:find(c.name .. " ", 1, true)
      local full = s and n:sub(s):match("^(%S+ %S+)")
      if full and M.LearnFull(g, full) then return true end
    end
  end
end

-- došlá pošta: odesílatel „Jméno Příjmení“ = moje jiná postava, když je jediná s tím křestním jménem bez příjmení
function M.ScanInboxNames()
  local g = me()
  for i = 1, (pc(GetInboxNumItems) or 0) do
    local _, _, sender = pc(GetInboxHeaderInfo, i)
    local first = type(sender) == "string" and sender:match("^(%S+) %S")
    if first then
      local hit, n = nil, 0
      for guid, c in pairs(DB.chars) do
        if guid ~= g and c.name == first and c.realm == realm() then n = n + 1; hit = (not c.full) and guid or hit end
      end
      if n == 1 and hit then M.LearnFull(hit, sender) end
    end
  end
end

-- seznam guildy: moje postava podle GUID
function M.ScanGuild()
  local g = me()
  if not (g and GetNumGuildMembers and GetGuildRosterInfo) then return end
  for i = 1, (pc(GetNumGuildMembers) or 0) do
    local r = { pc(GetGuildRosterInfo, i) }
    if r[17] == g then return M.LearnFull(g, r[1]) end
  end
end

-- ozvěna chatu: arg2 = odesílatel (celé jméno), arg12 = jeho GUID
local CHAT_EV = { "CHAT_MSG_SAY", "CHAT_MSG_YELL", "CHAT_MSG_GUILD", "CHAT_MSG_OFFICER", "CHAT_MSG_PARTY",
                  "CHAT_MSG_PARTY_LEADER", "CHAT_MSG_RAID", "CHAT_MSG_RAID_LEADER", "CHAT_MSG_EMOTE", "CHAT_MSG_CHANNEL" }
function M.ChatEcho(sender, guid)
  local g = me()
  if guid and g and guid == g then M.LearnFull(g, sender) end
end

-- ===== zásoby postav (3.12.: plán profese má počítat i s tím, co leží na jiné tvé postavě) =====
-- c.bags = { [itemID] = kusů } z bagů (při každé změně bagů a při odhlášení), c.bank = totéž z banky
-- (jen když je banka otevřená – jinak ji projít nejde); c.invT = kdy naposled
local function countBags(bags)
  local c, out = type(C_Container) == "table" and C_Container or nil, {}
  for _, bag in ipairs(bags) do
    local n = (c and pc(c.GetContainerNumSlots, bag)) or pc(GetContainerNumSlots, bag) or 0
    for s = 1, n do
      local id = (c and pc(c.GetContainerItemID, bag, s)) or pc(GetContainerItemID, bag, s)
      if id then
        local info = c and pc(c.GetContainerItemInfo, bag, s)
        local cnt
        if type(info) == "table" then cnt = info.stackCount else local _; _, cnt = pc(GetContainerItemInfo, bag, s) end
        out[id] = (out[id] or 0) + (cnt or 1)
      end
    end
  end
  return out
end
-- bagy 0..4 (+ reagent bag u novějšího klienta), banka -1, reagent banka -3 a bankovní bagy za nimi
-- 4.12.: index bagu na suroviny podle Enum.BagIndex.ReagentBag, když ho hra má (stejně jako AH modul)
function M.LastBag()
  local E = Enum and Enum.BagIndex
  local reag = E and E.ReagentBag
  if type(reag) == "number" and reag > 4 then return reag end
  return (NUM_BAG_SLOTS or 4) + (NUM_REAGENTBAG_SLOTS or 0)
end
local function bagLists()
  local last = M.LastBag()
  local bags, bank = {}, { -1, -3 }
  for b = 0, last do bags[#bags + 1] = b end
  for b = last + 1, last + (NUM_BANKBAGSLOTS or 7) do bank[#bank + 1] = b end
  return bags, bank
end
function M.SnapBags(logout)
  local g = me()
  local c = g and DB.chars[g]
  if not c then return end
  -- 3.12.: při odhlášení / /reload hra bagy už (nebo ještě) nevrací -> uložené bagy byly u všech postav prázdné
  -- a jiná postava pak nic „neměla“. Batoh má vždy sloty: 0 slotů = hra data nedala -> nepřepisovat.
  local cc = type(C_Container) == "table" and C_Container or nil
  local slots = (cc and pc(cc.GetContainerNumSlots, 0)) or pc(GetContainerNumSlots, 0) or 0
  if slots <= 0 then return end
  local b = countBags((bagLists()))
  -- při odhlášení: prázdný výsledek nebrat (sloty hra hlásí, předměty už ne), dobrý záznam z hraní zůstane
  if logout and next(b) == nil and c.bags and next(c.bags) ~= nil then return end
  c.bags, c.invT = b, time and time() or nil
end
function M.SnapBank()
  local g = me()
  local c = g and DB.chars[g]
  if not (c and M.bankOpen) then return end
  c.bank = countBags(select(2, bagLists()))
end

-- 3.12.: kolik postava potřebuje hotově na plány profesí (trenér + obchodník; zapisuje modul Profese do c.cash)
-- a kolik jí chybí podle zlata, které měla naposled (c.money). Vrací need, missing, { "Leatherworking", ... }
function M.CashNeed(c)
  local need, profs = 0, {}
  for prof, n in pairs((c and c.cash) or {}) do need = need + n; profs[#profs + 1] = prof end
  table.sort(profs)
  -- 3.12.: + zlato, které má na cestě poštou (odeslané z jiné postavy / ležící v jeho schránce) – po odeslání
  -- „chybí 2g“ zůstávalo, dokud se příjemce nepřihlásil
  return need, math.max(0, need - ((c and c.money) or 0) - ((c and c.mailGold) or 0)), profs
end

-- odeslaný dopis se zlatem: příjemci (moje postava) zapsat jako „na cestě“
function M.SentGold(to, copper)
  if not (DB and type(to) == "string" and copper and copper > 0) then return end
  local t = M.Target()
  local function match(c) return c and (c.full == to or c.name == to or to:sub(1, #c.name + 1) == c.name .. " ") end
  local c = t and match(t.c) and t.c
  if not c then for _, a in ipairs(M.Alts()) do if match(a.c) then c = a.c; break end end end
  if c then c.mailGold = (c.mailGold or 0) + copper end
end

-- u sebe: kolik zlata leží ve schránce (to „na cestě“ ještě nemám v penězích)
function M.ScanInboxGold()
  local c = DB and DB.chars[me() or ""]
  if not c then return end
  local n, sum = pc(GetInboxNumItems) or 0, 0
  for i = 1, n do
    local m = select(5, pc(GetInboxHeaderInfo, i))
    if type(m) == "number" then sum = sum + m end
  end
  c.mailGold = sum > 0 and sum or nil
end
function M.SnapMoney()
  local c = DB and DB.chars[me() or ""]
  if c then c.money = pc(GetMoney) or c.money end
end

-- kolik kusů má každá JINÁ moje postava (stejný realm a frakce – jen ty jdou poslat poštou):
-- celkem, { { name, n }, ... } od nejvíc
function M.AltCount(id)
  local tot, by = 0, {}
  if not (DB and id) then return 0, by end
  for _, a in ipairs(M.Alts()) do
    local n = ((a.c.bags or {})[id] or 0) + ((a.c.bank or {})[id] or 0)
      + ((AHAdvisor_Transit and pc(AHAdvisor_Transit, a.guid, id)) or 0)   -- v poště / koupené na cestě
    if n > 0 then tot = tot + n; by[#by + 1] = { name = M.Name(a.c), n = n } end
  end
  table.sort(by, function(x, y) return x.n > y.n end)
  return tot, by
end

-- příjemci: ostatní moje postavy na stejném realmu a ve stejné frakci (jinam pošta nejde), podle levelu
function M.Alts()
  local g, out = me(), {}
  local mine = (g and DB.chars[g]) or {}
  for guid, c in pairs(DB.chars) do
    if guid ~= g and c.name and c.realm == realm() and (not mine.faction or c.faction == mine.faction) then
      out[#out + 1] = { guid = guid, c = c }
    end
  end
  table.sort(out, function(a, b)
    if (a.c.level or 0) ~= (b.c.level or 0) then return (a.c.level or 0) > (b.c.level or 0) end
    return a.c.name < b.c.name
  end)
  return out
end

function M.Label(c)
  local cls = c.class and ((LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[c.class])
    or (c.class:sub(1, 1) .. c.class:sub(2):lower())) or ""
  return string.format("%s%s  |cffaaaaaa%s %s|r", M.Name(c), c.full and "" or " |cffff8040(příjmení?)|r", cls,
    tostring(c.level or "?"))
end

-- vybraný příjemce (pamatuje se); neplatný -> první
function M.Target()
  local alts = M.Alts()
  for _, a in ipairs(alts) do if a.guid == DB.to then return a end end
  DB.to = alts[1] and alts[1].guid or nil
  return alts[1]
end

-- ===== bagy =====
local function C() return type(C_Container) == "table" and C_Container or nil end
function M.Slots()
  local c, out = C(), {}
  for bag = 0, M.LastBag() do   -- i bag na suroviny (4.12.)
    local n = (c and pc(c.GetContainerNumSlots, bag)) or pc(GetContainerNumSlots, bag) or 0
    for s = 1, n do
      local id = (c and pc(c.GetContainerItemID, bag, s)) or pc(GetContainerItemID, bag, s)
      if id then
        local info = c and pc(c.GetContainerItemInfo, bag, s)
        local cnt, locked, bound
        if type(info) == "table" then cnt, locked, bound = info.stackCount, info.isLocked, info.isBound
        else local _; _, cnt, locked = pc(GetContainerItemInfo, bag, s) end
        out[#out + 1] = { bag = bag, slot = s, id = id, n = cnt or 1, locked = locked, bound = bound }
      end
    end
  end
  return out
end

local function freeSlots()
  local c, n = C(), 0
  -- jen běžné bagy: bag na suroviny bere jen suroviny (volné místo v něm nestačí na jiný předmět)
  for bag = 0, 4 do
    local f = (c and pc(c.GetContainerNumFreeSlots, bag)) or pc(GetContainerNumFreeSlots, bag) or 0
    n = n + (tonumber(f) or 0)
  end
  return n
end

-- ===== plány profesí příjemce (z modulu Profese přes aukci) =====
function M.Plans(guid)
  local ch = AHAdvisorDB and AHAdvisorDB.prof and AHAdvisorDB.prof[guid]
  local out = {}
  for key, p in pairs((ch and ch.profs) or {}) do
    if type(p) == "table" and p.plan then
      local ids = {}
      for _, r in ipairs(p.recipes or {}) do
        for _, g in ipairs(r.reag or {}) do if g.id then ids[g.id] = true end end
      end
      out[#out + 1] = { key = key, name = (key:gsub(" %-> plan$", "")), ids = ids }
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- co z bagu půjde na plán: celé stacky jeho materiálu (ne vázané na postavu); zamčené = už přiložené
function M.PlanStacks(plan)
  local st, free, kinds, seen = {}, 0, 0, {}
  for _, s in ipairs(M.Slots()) do
    if plan.ids[s.id] and not s.bound then
      st[#st + 1] = s
      if not s.locked then
        free = free + 1
        if not seen[s.id] then seen[s.id] = true; kinds = kinds + 1 end
      end
    end
  end
  return st, free, kinds
end

-- 3.12.: vyrobené věci (deník výroby v AH modulu) jako „plán“ k přiložení – vyrábí druid, prodává paladin.
-- Bez věcí, které jsou materiál do mého vlastního plánu (Heavy Armor Kit do Mystic kitu), a bez vázaných.
function M.MadePlan()
  if not AHAdvisor_MadeCost then return nil end
  local mine = {}
  for _, p in ipairs(M.Plans(me() or "")) do for id in pairs(p.ids or {}) do mine[id] = true end end
  local ids, any = {}, false
  for _, s in ipairs(M.Slots()) do
    if not s.bound and not mine[s.id] and pc(AHAdvisor_MadeCost, s.id) then ids[s.id] = true; any = true end
  end
  return any and { name = "vyrobené na prodej", ids = ids, made = true } or nil
end

-- ===== odeslání (vyplnit; potvrdí hráč) =====
-- c = záznam postavy; bez známého příjmení nepřepisovat, co sis do „To:“ dopsal ručně („Jméno Příjmení“)
local NOFULL = " Příjmení zatím neznám – dopiš ho do „To:“ ručně (po odeslání si ho zapamatuju), nebo na té postavě napiš cokoli do chatu (/s)."
function M.OpenSend(c, subject)
  if MailFrameTab_OnClick then pc(MailFrameTab_OnClick, nil, 2) end   -- záložka Send Mail
  local box = SendMailNameEditBox
  if box then
    local cur = pc(box.GetText, box) or ""
    if c.full or cur:sub(1, #c.name + 1) ~= c.name .. " " then pc(box.SetText, box, M.Name(c)) end
  end
  if SendMailSubjectEditBox and subject then pc(SendMailSubjectEditBox.SetText, SendMailSubjectEditBox, subject) end
end

-- odeslaný dopis: příjemce s dopsaným příjmením -> zapamatovat u vybrané postavy (jen když začíná jejím jménem)
function M.Sent(to)
  local t = M.Target()
  if t and not t.c.full and type(to) == "string" and to:sub(1, #t.c.name + 1) == t.c.name .. " " then
    M.LearnFull(t.guid, to)
  end
end

function M.SendGold(copper)
  local to = M.Target()
  if not to then M.status = "Nemáš jinou postavu (přihlas se na ni jednou)."; M.Refresh(); return false end
  local have = pc(GetMoney) or 0
  copper = math.max(0, math.min(copper, have - POSTAGE))
  if copper <= 0 then M.status = "Nemáš dost zlata."; M.Refresh(); return false end
  M.OpenSend(to.c, "Zlato")
  if SendMailSendMoneyButton then pc(SendMailSendMoneyButton.SetChecked, SendMailSendMoneyButton, true) end
  if SendMailCODButton then pc(SendMailCODButton.SetChecked, SendMailCODButton, false) end
  if MoneyInputFrame_SetCopper and SendMailMoney then pc(MoneyInputFrame_SetCopper, SendMailMoney, copper) end
  M.status = string.format("Připraveno: %s pro %s – potvrď tlačítkem Send.", money(copper), M.Name(to.c))
    .. (to.c.full and "" or NOFULL)
  M.Refresh()
  return copper
end

-- přiložit materiál plánu: celé nepřiložené stacky do volných příloh (nejvýš 12 na dopis)
function M.AttachPlan(plan)
  local to = M.Target()
  if not (to and plan) then return 0 end
  M.OpenSend(to.c, plan.made and "Na prodej" or ("Na " .. plan.name))
  local free = {}
  for i = 1, MAXSEND do
    if not (GetSendMailItem and pc(GetSendMailItem, i)) then free[#free + 1] = i end
  end
  local c, n = C(), 0
  local pick = (c and c.PickupContainerItem) or PickupContainerItem
  for _, s in ipairs((M.PlanStacks(plan))) do
    if #free == 0 then break end
    if not s.locked and pick and ClickSendMailItemButton then
      if ClearCursor then pc(ClearCursor) end
      pc(pick, s.bag, s.slot)
      pc(ClickSendMailItemButton, table.remove(free, 1))
      n = n + 1
    end
  end
  if ClearCursor then pc(ClearCursor) end
  local _, left = M.PlanStacks(plan)
  M.status = n > 0 and (string.format("Přiloženo %d stacků na %s pro %s – potvrď Send.%s", n, plan.name, M.Name(to.c),
    left > 0 and string.format(" Zbývá %d stacků na další dopis.", left) or "") .. (to.c.full and "" or NOFULL))
    or (#free == 0 and "Přílohy jsou plné – nejdřív odešli dopis." or "V bagu nic z plánu není.")
  M.Refresh()
  return n
end

-- ===== došlá pošta: Vybrat vše =====
local collect = { on = false }
M.collect = collect
local function later(f) if C_Timer and C_Timer.After then C_Timer.After(M.STEP, f) else f() end end

function M.CollectAll()
  if collect.on then return M.StopCollect("Zastaveno.") end
  collect.on, collect.start, collect.items, collect.steps = true, pc(GetMoney) or 0, 0, 0
  M.status = "Vybírám poštu…"
  M.Refresh()
  M.CollectStep()
end

function M.StopCollect(why)
  if not collect.on then return end
  collect.on = false
  local got = (pc(GetMoney) or 0) - (collect.start or 0)
  M.status = (why and (why .. " ") or "") .. string.format("Vybráno: %s, předmětů %d.", money(math.max(0, got)), collect.items)
  M.Refresh()
end

-- jeden krok: od posledního dopisu (vybraný dopis bez obsahu hra smaže a čísla se posunou); dobírku a GM ne
function M.CollectStep()
  if not collect.on then return end
  if not M.open then return M.StopCollect() end
  collect.steps = collect.steps + 1
  if collect.steps > 400 then return M.StopCollect() end
  local n = pc(GetInboxNumItems) or 0
  for i = n, 1, -1 do
    local _, _, _, _, cash, cod, _, hasItem, _, _, _, _, isGM = pc(GetInboxHeaderInfo, i)
    if (cod or 0) == 0 and not isGM then
      if (cash or 0) > 0 then
        pc(TakeInboxMoney, i)
        return later(M.CollectStep)
      end
      if hasItem then
        if freeSlots() == 0 then return M.StopCollect("Plné bagy.") end
        for j = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
          if pc(GetInboxItem, i, j) then
            pc(TakeInboxItem, i, j)
            collect.items = collect.items + 1
            return later(M.CollectStep)
          end
        end
      end
    end
  end
  M.StopCollect()
end

-- kolik je co vybrat (bez dobírky)
function M.InboxCount()
  local n, cnt, cash = pc(GetInboxNumItems) or 0, 0, 0
  for i = 1, n do
    local _, _, _, _, m, cod, _, hasItem, _, _, _, _, isGM = pc(GetInboxHeaderInfo, i)
    if (cod or 0) == 0 and not isGM and ((m or 0) > 0 or hasItem) then cnt = cnt + 1; cash = cash + (m or 0) end
  end
  return cnt, cash
end

-- ===== panel =====
local F = {}
M.F = F

local function btn(parent, w, h, onClick, font)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(w, h)
  pc(b.SetNormalFontObject, b, font or "FHFontNormal")
  pc(b.SetHighlightFontObject, b, "FHFontHighlight")
  b:SetScript("OnClick", onClick)
  return b
end
local function fs(parent, font, w)
  local f = parent:CreateFontString(nil, "OVERLAY", font or "FHFontNormal")
  if w then f:SetWidth(w) end
  f:SetJustifyH("LEFT")
  return f
end

function M.Build()
  if F.frame then return F.frame end
  local ok, f = pcall(CreateFrame, "Frame", "ForeverHelperMail", UIParent, "BasicFrameTemplateWithInset")
  if not ok or not f then
    f = CreateFrame("Frame", "ForeverHelperMail", UIParent)
    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.07, 0.94)
  end
  F.frame = f
  f:SetSize(W, 300)
  f:SetFrameStrata("HIGH")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  F.title = fs(f, "FHFontNormal", W - 70)   -- vpravo místo na zavření
  pcall(F.title.SetWordWrap, F.title, false)
  F.title:SetPoint("TOPLEFT", 36, -6)
  if FH.ShotButton then FH.ShotButton(f, 8, -2) end   -- pořídit snímek
  F.title:SetText(tx("Pošta – ForeverHelper"))
  F.lTo = fs(f, "FHFontNormalLarge", W - 20)
  F.lTo:SetText(tx("Komu"))
  F.chars = {}
  F.lGold = fs(f, "FHFontNormalLarge", W - 20)
  F.lGold:SetText(tx("Poslat zlato"))
  F.gold = {}
  for i, c in ipairs(QUICK) do
    F.gold[i] = btn(f, GOLD_W, 28, function() M.SendGold(c) end)
    F.gold[i]:SetText(tx(math.floor(c / 10000) .. "g"))
  end
  F.goldAll = btn(f, GOLD_W, 28, function() M.SendGold((pc(GetMoney) or 0) - 10000) end)
  F.goldAll:SetText(tx("vše"))
  -- chybí příjemci na plán profese (trenér + obchodník) -> poslat přesně tolik (zaokrouhleno nahoru na stříbro)
  F.goldNeed = btn(f, W - 20, 28, function()
    local t = M.Target()
    local _, miss = M.CashNeed(t and t.c)
    if miss > 0 then M.SendGold(math.ceil(miss / 100) * 100) end
  end, "FHFontNormalSmall")
  F.lPlan = fs(f, "FHFontNormalLarge", W - 20)
  F.lPlan:SetText(tx("Nakoupené na plán"))
  F.plans = {}
  F.planNone = fs(f, "FHFontDisableSmall", W - 20)
  F.lIn = fs(f, "FHFontNormalLarge", W - 20)
  F.lIn:SetText(tx("Došlá pošta"))
  F.collect = btn(f, W - 20, 32, function() M.CollectAll() end, "FHFontNormalLarge")
  F.status = fs(f, "FHFontHighlightSmall", W - 20)
  pcall(F.status.SetWordWrap, F.status, true)
  f:Hide()
  return f
end

local function pool(t, i, mk)
  if not t[i] then t[i] = mk() end
  return t[i]
end

function M.Refresh()
  local f = F.frame
  if not (f and f:IsShown()) then return end
  local y = -32
  -- 4.12.: výška podle textu (při písmu 17 a zvětšení okna lezl text 2řádkových tlačítek přes okraj
  -- a nadpis „Došlá pošta“ do tlačítka pod ním). Tlačítko: text zalomit uvnitř, výška = text + okraj.
  local function place(w, h, x)
    w:ClearAllPoints()
    w:SetPoint("TOPLEFT", x or 10, y)
    w:Show()
    local fs = w.GetFontString and w:GetFontString()
    if fs then
      local bw = w:GetWidth()
      if type(bw) == "number" and bw > 30 then pc(fs.SetWidth, fs, bw - 18) end
      pc(fs.SetWordWrap, fs, true)
      local sh = pc(fs.GetStringHeight, fs)
      if type(sh) == "number" then
        local need = sh + 16
        if need > h - 2 then h = need + 2 end
        w:SetHeight(h - 2)
      end
    elseif w.GetStringHeight then
      local sh = pc(w.GetStringHeight, w)
      if type(sh) == "number" and sh + 6 > h then h = sh + 6 end
    end
    y = y - h
  end
  -- komu
  place(F.lTo, 22)
  local alts, to = M.Alts(), M.Target()
  for _, b in ipairs(F.chars) do b:Hide() end
  for i, a in ipairs(alts) do
    if i > 8 then break end
    local b = pool(F.chars, i, function() return btn(f, W - 20, 26, function(self) DB.to = self.guid; M.Refresh() end) end)
    b.guid = a.guid
    b:SetText(tx((a.guid == (to and to.guid) and "|cff40ff40> " or "") .. M.Label(a.c)))
    place(b, 28)
  end
  if #alts == 0 then
    F.planNone:SetText(tx("Žádná jiná postava – přihlas se na ni jednou, addon si ji zapamatuje."))
  end
  -- zlato
  y = y - 6
  place(F.lGold, 22)
  for i, b in ipairs(F.gold) do
    b:ClearAllPoints(); b:SetPoint("TOPLEFT", 10 + (i - 1) * (GOLD_W + 4), y); b:Show()
    pc(b.SetEnabled, b, to ~= nil)
  end
  F.goldAll:ClearAllPoints(); F.goldAll:SetPoint("TOPLEFT", 10 + #F.gold * (GOLD_W + 4), y); F.goldAll:Show()
  pc(F.goldAll.SetEnabled, F.goldAll, to ~= nil)
  y = y - 32
  local need, miss, profs = M.CashNeed(to and to.c)
  if miss > 0 then
    F.goldNeed:SetText(tx(string.format("Chybí na %s: %s – poslat", table.concat(profs, ", "),
      money(math.ceil(miss / 100) * 100))))
    place(F.goldNeed, 30)
  elseif need > 0 then
    F.goldNeed:SetText(tx("|cff40ff40Na plán " .. table.concat(profs, ", ") .. " má dost|r"))
    pc(F.goldNeed.SetEnabled, F.goldNeed, false)
    place(F.goldNeed, 30)
  else
    F.goldNeed:Hide()
  end
  if miss > 0 then pc(F.goldNeed.SetEnabled, F.goldNeed, true) end
  -- plány příjemce
  y = y - 6
  place(F.lPlan, 22)
  for _, b in ipairs(F.plans) do b:Hide() end
  local plans = to and M.Plans(to.guid) or {}
  local made = to and M.MadePlan()
  if made then plans = { unpack(plans) }; table.insert(plans, 1, made) end
  for i, p in ipairs(plans) do
    if i > 5 then break end
    local b = pool(F.plans, i, function() return btn(f, W - 20, 28, function(self) M.AttachPlan(self.plan) end) end)
    b.plan = p
    local _, left, kinds = M.PlanStacks(p)
    b:SetText(tx(left > 0 and string.format("%s: přiložit %d stacků (%d druhů)", p.name, math.min(left, MAXSEND), kinds)
      or (p.name .. ": v bagu nic z plánu")))
    pc(b.SetEnabled, b, left > 0)
    place(b, 30)
  end
  if #plans == 0 then
    F.planNone:SetText(tx(to and (M.Name(to.c) .. " nemá plán poslaný do aukce (Profese -> Plán na skill -> Nákup poslat do aukce).")
      or "Žádná jiná postava – přihlas se na ni jednou, addon si ji zapamatuje."))
    place(F.planNone, 30)
  else
    F.planNone:Hide()
  end
  -- došlá pošta
  y = y - 6
  place(F.lIn, 22)
  local cnt, cash = M.InboxCount()
  -- 4.12.: „(15, 35s 55c)“ se četlo jako 15 goldů -> počet dopisů slovy
  F.collect:SetText(tx(collect.on and "Zastavit" or (cnt > 0 and string.format("Vybrat vše: %d %s%s", cnt,
    cnt == 1 and "dopis" or (cnt < 5 and "dopisy" or "dopisů"),
    cash > 0 and (" · " .. money(cash)) or "") or "Nic k vybrání")))
  pc(F.collect.SetEnabled, F.collect, collect.on or cnt > 0)
  place(F.collect, 38)
  F.status:SetText(tx(M.status or ""))
  local sh = pc(F.status.GetStringHeight, F.status)
  place(F.status, math.max(40, (tonumber(sh or 0) or 0) + 8))
  f:SetHeight(-y + 10)
end


function M.Show(on)
  M.Build()
  local f = F.frame
  if on then
    f:ClearAllPoints()
    if MailFrame then f:SetPoint("TOPLEFT", MailFrame, "TOPRIGHT", 4, 0) else f:SetPoint("LEFT", UIParent, "LEFT", 400, 0) end
    -- 3.12.: po zavření pošty panel zůstával (MAIL_CLOSED nechodí vždy, např. zavření přes ovladač) ->
    -- schovat se spolu s oknem pošty
    if MailFrame and MailFrame.HookScript and not M.hooked then
      M.hooked = true
      pcall(MailFrame.HookScript, MailFrame, "OnHide", function() M.Closed() end)
    end
    f:Show()
    -- ConsolePort: kurzor ovladače smí i na náš panel (vedle okna pošty, nic jiného nevyřazuje)
    local CS = _G.ConsolePortUIStackHandler
    if CS and CS.SetFrame then pcall(CS.SetFrame, CS, f, true) end
    M.Refresh()
  else
    f:Hide()
  end
end

-- pošta zavřená (událost MAIL_CLOSED nebo schované okno pošty)
function M.Closed()
  M.open = false
  if collect.on then M.StopCollect() end
  if F.frame then F.frame:Hide() end
end

-- ===== události =====
local ev = CreateFrame("Frame")
M.ev = ev
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "PLAYER_LEVEL_UP", "MAIL_SHOW", "MAIL_CLOSED",
                     "MAIL_INBOX_UPDATE", "MAIL_SEND_SUCCESS", "BAG_UPDATE_DELAYED", "PLAYER_MONEY",
                     "PLAYER_LOGOUT", "BANKFRAME_OPENED", "BANKFRAME_CLOSED", "PLAYERBANKSLOTS_CHANGED" }) do
  pcall(ev.RegisterEvent, ev, e)
end
pcall(ev.RegisterEvent, ev, "GUILD_ROSTER_UPDATE")
-- chat jen dokud neznám celé jméno téhle postavy (pak odhlásit – v obchodní čtvrti chodí stovky zpráv)
local function chatWatch(on)
  for _, e in ipairs(CHAT_EV) do pcall(on and ev.RegisterEvent or ev.UnregisterEvent, ev, e) end
end
M.chatWatch = chatWatch
-- odeslaný dopis: komu (kvůli ručně dopsanému příjmení)
if hooksecurefunc then pcall(hooksecurefunc, "SendMail", function(to)
  M.lastTo = to
  M.lastMoney = pc(GetSendMailMoney) or 0   -- přiložené zlato (dobírka se nepočítá – SendMoney vs COD)
  if SendMailCODButton and SendMailCODButton.GetChecked and SendMailCODButton:GetChecked() then M.lastMoney = 0 end
end) end
local pend, snapPend = false, false
-- bagy: zapamatovat nejvýš jednou za 2 s (BAG_UPDATE_DELAYED chodí často)
local function snapLater()
  if snapPend then return end
  snapPend = true
  local function go() snapPend = false; M.SnapBags(); M.SnapBank() end
  if C_Timer and C_Timer.After then C_Timer.After(2, go) else go() end
end
ev:SetScript("OnEvent", function(_, event, a1, a2, _, _, _, _, _, _, _, _, _, a12)
  if event == "ADDON_LOADED" then
    if a1 ~= "ForeverHelper" then return end
    FHMailDB = FHMailDB or {}
    DB = FHMailDB
    DB.chars = DB.chars or {}
    M.DB = DB
  elseif not DB then
    return
  elseif event == "PLAYER_LOGIN" or event == "PLAYER_LEVEL_UP" then
    M.Remember()
    if event == "PLAYER_LEVEL_UP" and DB.chars[me() or ""] then DB.chars[me()].level = a1 end
    if event == "PLAYER_LOGIN" then
      snapLater()
      M.SnapMoney()
      M.ProbeAPI()
      M.ScanGuild()
      local c = DB.chars[me() or ""]
      chatWatch(c and not c.full)
    end
  elseif event:sub(1, 9) == "CHAT_MSG_" then
    M.ChatEcho(a2, a12)
    local c = DB.chars[me() or ""]
    if c and c.full then chatWatch(false) end
  elseif event == "GUILD_ROSTER_UPDATE" then
    local c = DB.chars[me() or ""]
    if c and not c.full then M.ScanGuild() end
  elseif event == "PLAYER_LOGOUT" then
    M.SnapBags(true)
    if (pc(GetMoney) or 0) > 0 then M.SnapMoney() end   -- při /reload hra občas hlásí 0 -> nepřepsat
  elseif event == "BANKFRAME_OPENED" then
    M.bankOpen = true
    M.SnapBags(); M.SnapBank()
  elseif event == "BANKFRAME_CLOSED" then
    M.SnapBags(); M.SnapBank()
    M.bankOpen = false
  elseif event == "PLAYERBANKSLOTS_CHANGED" then
    snapLater()
  elseif event == "MAIL_SHOW" then
    M.open, M.status = true, nil
    M.Remember()
    M.Show(true)
  elseif event == "MAIL_CLOSED" then
    M.Closed()
  elseif event == "MAIL_SEND_SUCCESS" then
    M.Sent(M.lastTo)
    M.SentGold(M.lastTo, M.lastMoney)
    M.status = (M.lastMoney or 0) > 0 and ("Odesláno, " .. money(M.lastMoney) .. " je na cestě.") or "Odesláno."
    M.lastMoney = 0
    M.Refresh()
  end
  if event == "BAG_UPDATE_DELAYED" then snapLater() end
  if event == "PLAYER_MONEY" and DB then M.SnapMoney() end
  if event == "MAIL_INBOX_UPDATE" and DB then pcall(M.ScanInboxNames); pcall(M.ScanInboxGold) end
  if not (event == "BAG_UPDATE_DELAYED" or event == "PLAYER_MONEY" or event == "MAIL_INBOX_UPDATE") then return end
  if F.frame and F.frame:IsShown() and not pend then
    -- bagy / peníze / pošta: překreslit nejvýš jednou za 0,3 s
    pend = true
    local function go() pend = false; M.Refresh() end
    if C_Timer and C_Timer.After then C_Timer.After(0.3, go) else go() end
  end
end)
