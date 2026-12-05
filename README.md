# ForeverHelper

Addon pro **WoW: Forever** (všechno v jednom): rady pro aukci, panel questů (co vzít, kam jít, co odevzdat,
šipka k cíli, ! a ? na mapě), okno profesí s plánem na skill, pošta mezi vlastními postavami, dungeony s mapami,
lodě a vzducholodě, buffy. Nastavení: tlačítko u minimapy nebo `/fh`.

## Instalace / aktualizace

1. Nahoře na stránce **Code → Download ZIP**.
2. Ze zipu zkopíruj složku **`ForeverHelper`** do `World of Warcraft/_forever_/Interface/AddOns/`
   (starou složku `ForeverHelper` nahraď celou).
3. Spusť hru. Po aktualizaci stačí `/reload`, po první instalaci restart hry.

Tvoje nastavení a data zůstávají ve `WTF/…/SavedVariables`, aktualizace je nepřepíše.

**Steam Deck – ikona na ploše:** jednou v Desktop mode otevři Konsole a vlož
`curl -fsSL https://raw.githubusercontent.com/bajzany/ForeverHelper/main/nainstaluj_ikonu.sh | bash` –
vznikne ikona „Aktualizovat ForeverHelper“; kliknutí (při vypnuté hře) stáhne nejnovější verzi a starou zazálohuje.

Verze = datum vydání v `VERSION.txt`.

## Licence a autoři dat

GPL-3.0 (soubor `LICENSE`). Data questů a NPC pocházejí z **QuestieDB / Questie** (GPL-3.0, Questie tým),
data profesí, dungeonů a cest z addonu **OneForAll** (GPL-3.0) – patří jejich autorům.
