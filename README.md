# lightbrary

Narzędzie do **wielokrotnego przeglądania archiwum zdjęć**: ocenianie,
porównywanie i usuwanie. Nie katalog i nie tagger — sortownik.

macOS i iOS, wszystko lokalnie, nic nie opuszcza urządzeń.

**Do pobrania:** [App Store](https://apps.apple.com/app/lightbrary/id6812906504)
(Mac i iPhone, jedna aplikacja), na Maca także obraz dysku na
[lightbrary.app/download](https://lightbrary.app/download). Eksporter cech
z biblioteki ma własne, publiczne repozytorium:
[lightbrary-exporter](https://github.com/RadioErewan/lightbrary-exporter).

## Po co to jest

Archiwum, przez które nikt nigdy nie przejdzie, to nie archiwum — to kopia
zapasowa czegoś, co przestało istnieć w chwili zapisania. Problemem nie jest
miejsce na dysku, tylko dostępność.

Stąd jedno założenie, z którego wynika reszta: **praca rozłożona na lata
i wiele podejść**, nie na jedno posiedzenie. Wracasz po tygodniu i trafiasz
tam, gdzie skończyłeś. Pominięcie kosztuje tyle co ocena. Ocena jest względna,
bo gust się zmienia.

## Co potrafi

**Ocenianie** — jedna waga ciągła 0–5. Klawisze `1`–`5` ustawiają wprost,
`−`/`+` przesuwają o ćwierć punktu, na telefonie robi to gest w pionie.
Gwiazdki są tylko widokiem tej liczby.

**Parowanie** — wykrywa serie podobnych zdjęć (Vision, na urządzeniu)
i przepuszcza je przez turniej „które z tych dwóch jest lepsze". Seria z N
zdjęć kosztuje N−1 decyzji. Wynik zależy od tego, **kogo pokonałeś**, nie od
samego zwycięstwa.

**Filtrowanie** — zakres lat, stan oceny, zakres gwiazdek, cechy policzone
przez system, a na macOS także szukanie po treści: etykiety scen, imiona osób,
nazwy miejsc i tekst odczytany ze zdjęć. Każdy warunek niesie własny licznik,
więc widać, ile czego jest, **zanim** się go wybierze. Na macOS filtr jest
kolumną przy krawędzi okna, na telefonie arkuszem.

**Cechy** — poruszone, źle naświetlone, z zamkniętymi oczami, zrzuty ekranu.
Są **warunkiem filtru i porządkiem**, nie osobnym ekranem: „od najbardziej
poruszonych" to takie samo kryterium jak rok czy liczba gwiazdek, więc siatka,
ocenianie i pasek miniatur widzą ten sam zbiór w tej samej kolejności. Żadna
z tych liczb nie dotyka wagi zdjęcia — to pomiar systemu, nie ocena. Czyta je
z baz biblioteki **eksporter** (osobny program na Macu, poza sklepem), a obie
aplikacje dostają je plikiem w folderze wymiany, więc działają bez sieci.

**Metadane** — na macOS panel boczny z techniką zdjęcia i tym, co widzi
system. Na telefonie arkusz na żądanie.

**Pasek miniatur** pod zdjęciem (`T` na Macu) — widoczna kolejka: co będzie
następne i skąd się przyszło, ze skokiem dalej niż o jedno zdjęcie bez
wychodzenia do siatki.

**Podgląd 1:1** (`Z` na Macu, dwuklik na telefonie) — jedyne miejsce
z prawdziwymi pikselami, bo tylko tam da się ocenić ostrość.

**Import z folderu** (tylko Mac, File → Import from Folder…, ⇧⌘I) — przegląd
zdjęć z dysku, zanim trafią do Zdjęć: gwiazdki, `X` pomija, kolejność „od
najsłabszych" według oceny estetyki Vision. Para RAW+JPEG to jedna klatka.
Wybrane idą do albumu jako kopie, z gwiazdkami, opcjonalnie skonwertowane do
HEIC. Folder źródłowy jest otwierany tylko do odczytu i nigdy się nie zmienia.

**Synchronizacja** między urządzeniami przez plik w folderze, który sam
wskażesz — zwykle w iCloud Drive, ale równie dobrze Google Drive czy OneDrive.

## Czego potrzebujesz

- macOS 27+ / iOS 27+ (`PHAsset.rating` istnieje dopiero od tych wersji)
- Xcode i [xcodegen](https://github.com/yonaskolb/XcodeGen)
- konto deweloperskie Apple

```bash
brew install xcodegen
```

Team ID trzymamy poza repozytorium. Utwórz `Local.xcconfig`:

```
LIGHTBRARY_TEAM_ID = XXXXXXXXXX
```

## Budowanie

```bash
./install.sh            # macOS: buduje (Debug) i uruchamia
./install.sh release    # macOS z optymalizacją — płynność oceniaj tylko na tym
./install.sh exporter   # eksporter w pasku menu
LIGHTBRARY_DEVICE=… ./install.sh ios   # iPhone podłączony kablem
```

Identyfikator telefonu:

```bash
xcrun devicectl list devices
```

Przy darmowym koncie podpis na telefonie wygasa po 7 dniach.

## Uprawnienia

Aplikacje proszą tylko o dostęp do biblioteki zdjęć i działają w piaskownicy —
nie czytają baz biblioteki ani nie potrzebują Pełnego dostępu do dysku.

Cechy, szukanie po treści i panel metadanych pochodzą z **eksportera**: on
otwiera bazy wewnątrz pakietu biblioteki, wyłącznie do odczytu. Na macOS 27
wystarcza mu zgoda na zdjęcia; Pełny dostęp do dysku jest tylko zapasowym
wyjściem, gdy sam zgłosi, że nie może ich przeczytać.

## Synchronizacja

Na każdym urządzeniu wskaż **ten sam folder** (menu synchronizacji →
„wybierz folder wymiany"), potem „synchronizuj teraz".

Każde urządzenie pisze własny plik i czyta cudze — dzięki temu równoległe
zapisy nie mają jak wejść sobie w drogę. Odciski wizualne przyjeżdżają gotowe,
więc drugie urządzenie nie musi liczyć całego archiwum od nowa.

## Dlaczego tak, a nie inaczej

Powody wszystkich nieoczywistych decyzji — wraz z tym, co zmierzyliśmy
i co okazało się błędem — są w [DECYZJE.md](DECYZJE.md).

## Licencja

MIT.
