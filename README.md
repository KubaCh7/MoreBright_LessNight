<p align="center">
  <a href="https://github.com/KubaCh7/MoreBright_LessNight/releases/latest/download/MoreBrightLessNight.dmg">
    <img alt="Pobierz na macOS (DMG)" src="https://img.shields.io/badge/Pobierz_na_macOS-DMG-0071e3?style=for-the-badge&logo=apple&logoColor=white" height="44">
  </a>
  <br>
  <sub>macOS 14+ · Apple Silicon · <a href="https://github.com/KubaCh7/MoreBright_LessNight/releases/latest">informacje o wersji</a></sub>
</p>

# MoreBright_ClearNight

Aplikacja menu bar na macOS 14+ (Apple Silicon), która podnosi jasność SDR ponad systemowe maksimum (ok. 500 nitów) do jasności utrzymywalnej panelu XDR (ok. 1000 nitów), opcjonalnie do szczytowej (1600 nitów).

## Jak to działa

Dwie techniki do wyboru (Ustawienia → Zaawansowane). Obie wymagają ekranu z EDR headroom (`maximumPotentialExtendedDynamicRangeColorComponentValue > 1`).

**Tabela transferu (domyślna, jak BetterDisplay „color table”, Lunar i BrightIntosh)**
- Okno 1×1 px w lewym górnym rogu, poziom `CGShieldingWindowLevel()+1`, prezentuje wartość EDR 1.6 z częstotliwością 5 Hz. To tylko „wyzwalacz”, który utrzymuje w macOS zapas EDR.
- Samo podbicie robi `CGSetDisplayTransferByTable`: bieżąca tabela ekranu × `k`, gdzie `k = gain^(1/2.2)`.
- Dla krzywej potęgowej `(k·x)^γ = k^γ·x^γ`, czyli to czyste liniowe wzmocnienie każdego kanału. Kolor i white point zostają, a to, co system miał w tabeli, jest zachowane.
- Działa w potoku wyświetlania, więc ⌘Tab, przesuwanie biurek trzema palcami i Mission Control go nie przerywają.
- Co 2 s aplikacja sprawdza, czy ktoś nie podmienił tabeli, i w razie potrzeby nakłada podbicie od nowa.
- Krótkie spadki headroomu (do 2 s, np. przy ⌘Tab) są przeczekiwane, dłuższe są śledzone. Okno-wyzwalacz prosi o tyle EDR, ile potrzebuje wybrany tryb (wcześniej stałe ×1,6). Ustawienia → Ekrany pokazują ostatnie ograniczenie z prawdopodobną przyczyną (np. tryb niskiego zużycia energii).
- Mnożnik jest ograniczany tak, żeby **najwyższy kanał** kończył dokładnie na bieżącym headroomie. True Tone i Night Shift ocieplają biel, więc krzywa czerwona kończy się wyżej niż niebieska. Bez tego limitu ciepłe kanały byłyby ucinane pierwsze, a biel robiłaby się niebieskawa. Przy tabeli transferu wzmocnienie podąża za bieżącym headroomem bez przetrzymywania i zgadywania.
- macOS sam przywraca tabele po zakończeniu procesu, więc crash niczego nie zostawia.

**Nakładka multiply (alternatywa)**
- Pełnoekranowe, przezroczyste okno (`CAMetalLayer`, `rgba16Float`, extended linear sRGB, `compositingFilter = "multiply"`) mnoży wszystko pod sobą przez stałą wartość > 1.
- Widzą je zrzuty ekranu i test kolorów, ale animacje okien mogą je na chwilę przyciemnić.

**Wspólne**
- macOS daje zapas EDR tylko warstwie, która ciągle prezentuje klatki, stąd 5 Hz. Przy 1× okna znikają, a pętla staje.
- Wzmocnienie = `min(żądanie, headroom)`. Krótkie spadki headroomu są przeczekiwane do 10 s.

### Tryby i suwak

Wybór w popoverze: **Standard / 1000 nit / 1600 nit**. Zasada: **100% jasności macOS = 100% wybranego maksimum.**

- Suwak i klawisze F1/F2 to zwykła jasność macOS 0–100% (`DisplayServicesSetBrightness`, zapis tylko przy ruchu suwakiem).
- W trybie 1000 lub 1600 nakładka mnoży cały obraz przez stały czynnik `maks. nity / 500` (×2 lub ×3,2, nigdy powyżej headroomu). macOS 100% daje więc 1000 albo 1600 nitów, a każdy niższy poziom skaluje się proporcjonalnie.
- Klawisze jasności, auto-jasność i Centrum sterowania działają natywnie. Aplikacja niczego nie zapisuje z powrotem i nie przechwytuje klawiszy.
- Tryb 1600 przy pierwszym włączeniu wymaga potwierdzenia. Gdy macOS daje mniej zapasu EDR, niż tryb chce (np. przy nagrzanym panelu), wzmocnienie jest **ograniczane** do tego zapasu (bez przycinania), a popover pokazuje „Panel daje teraz do X nit”. Ostrzeżenie „Highlights clipped” pojawia się tylko przy faktycznym przycinaniu.

### Kolory per ekran

Ustawienia → **Kolor**: jasność, kontrast i gamma dla wszystkich kanałów albo osobno dla R, G i B, jak w panelu sterowania NVIDIA. Ustawienia są zapisywane per fizyczny ekran (producent, model, numer seryjny), więc wracają po odłączeniu i podłączeniu monitora oraz po restarcie aplikacji.

- Krzywe trafiają do tabeli transferu ekranu razem z podbiciem jasności. Wspólna tabela, więc jedno nie nadpisuje drugiego.
- Działa też na ekranach bez EDR.
- **Digital vibrance** (jeden suwak): 0 % = szaro, 50 % = bez zmian, 100 % = bardzo kolorowo (3× nasycenia). Działa przez profil ICC ekranu: aplikacja mierzy kolory i krzywe ekranu przez ColorSync, zamienia primaries na `M·S⁻¹` (S = macierz nasycenia w świetle liniowym) i instaluje profil dla tego ekranu. Biel, szarości i jasność zostają. Profil jest zdejmowany przy wyjściu z aplikacji i przy 50 %.
- Wbudowany ekran stosuje profil odwrotnie, więc dostaje `1/s` (monitory zewnętrzne normalnie). Po wgraniu albo zdjęciu profilu boost jest od razu nakładany ponownie, a profil po crashu jest sprzątany przy starcie. Profile z tablicami LUT nie są używane: wbudowany ekran robił z nimi wszystko niebieskie.

### Testy kolorów

`Tests/ColorTests/main.swift` działa na Macu w CI (build i release) i blokuje release, gdy coś nie przechodzi:
- profile neutralne nic nie zmieniają (sRGB, Display P3, profil ekranu runnera),
- Digital vibrance 0% i 100%: szarości i jasność zostają, nasycenie ×0,05 / ×3, odwrócenie dla wbudowanego ekranu,
- zapas EDR: krótkie tąpnięcia (do 2 s) nie przyciemniają, dłuższe spadki są śledzone,
- instalacja profilu na ekranie i przywrócenie oryginału,
- end-to-end: okno z kolorem, zrzut `screencapture`, pomiar tego, co WindowServer naprawdę wysyła na ekran.

```bash
swiftc -O -o colortests MoreBrightLessNight/Color/*.swift MoreBrightLessNight/System/HeadroomFollower.swift Tests/ColorTests/main.swift && ./colortests
```

### Harmonogram i reguły aplikacji

- **Harmonogram** (Ustawienia → Ogólne): przełączanie trybu o wschodzie i zachodzie słońca (np. 1600 po wschodzie, Standard po zachodzie) albo o własnych godzinach.
  - Wschód i zachód są liczone lokalnie wzorem NOAA z przybliżonej lokalizacji. Zgoda na lokalizację jest potrzebna raz, pozycja jest zapamiętywana i odświeżana raz na dobę.
  - Działa jak Night Shift: ręczna zmiana obowiązuje do następnego przełączenia.
- **Reguły aplikacji** (Ustawienia → Aplikacje): gdy wybrana aplikacja jest na pierwszym planie, jej tryb zastępuje wybraną jasność (np. Lightroom → Standard).

### Przesuwanie okien: fn + lewy przycisk

Popover albo Ustawienia → Ogólne → **fn + lewy przycisk przesuwa okna** (domyślnie wyłączone). Trzymasz fn i przeciągasz lewym przyciskiem w dowolnym miejscu okna, a ono jedzie za kursorem i wychodzi na wierzch.

- Wymaga zgody na Dostępność. Aplikacja jest podpisana ad-hoc, więc po aktualizacji macOS może chcieć zgody ponownie (usuń ją z listy i dodaj jeszcze raz).
- Obserwowane są tylko zmiany klawiszy modyfikujących (pasywny monitor `NSEvent`), nigdy wpisywane znaki.
- `CGEventTap` obejmuje wyłącznie lewy przycisk myszy i jest włączony tylko, gdy fn jest wciśnięty. Dzięki temu przeciąganie nie zaznacza tekstu w aplikacji pod spodem. Zwykłe fn + klik jest przekazywane dalej.
- Ruch jest płynny: pozycja idzie z każdego zdarzenia myszy, a starsze pozycje są pomijane, gdy aplikacja nie nadąża. Test w CI wysyła 120 zdarzeń na sekundę i wymaga co najmniej 85% tego, co dana maszyna w ogóle potrafi.
- Ustawienia → Ogólne → Okna pokazują pomiar ostatniego przesunięcia: aplikacja, ruchy na sekundę, czas startu i najwolniejszy ruch.
- Puszczenie fn w trakcie nie upuszcza okna: jedzie, dopóki trzymasz lewy przycisk.
- Okna na pełnym ekranie, Dock i pasek menu są pomijane.
- Test end-to-end w CI (blokuje release): wciska fn, przeciąga i sprawdza pozycję okna innego procesu. Lokalnie terminal potrzebuje zgody na Dostępność, inaczej ta część jest pomijana.

```bash
swiftc -o movertests MoreBrightLessNight/System/WindowMover.swift Tests/WindowMoverTests/main.swift && ./movertests
```

### Zero ingerencji (Vorsaint)

- Brak własnego HUD/OSD/toastu. Jedyny UI to popover i okno Ustawień.
- Brak `CGEventTap` na klawiaturze, `IOHIDManager` i jakiejkolwiek obsługi F1/F2/F10-F12 i klawiszy multimedialnych. Skrót globalny to Carbon `RegisterEventHotKey`, który dostaje wyłącznie własną kombinację (domyślnie ⌃⌥⌘B).
- Zero CoreAudio i zero głośności.
- Jasność czytana pasywnie: callback `DisplayServicesRegisterForBrightnessChangeNotifications` plus odczyt kontrolny 1 Hz (2 Hz tylko, gdy callback jest niedostępny). Nigdy nie ma zapisu zwrotnego. Suwak po prostu podąża za systemem.

### Bezpieczeństwo

- **Wstrzymuj podczas wideo** (przełącznik w popoverze i w Ustawieniach, domyślnie włączony). Wideo HDR samo korzysta z zapasu EDR, a podbicie tabelą przepala jego jasne partie. Co 2 s aplikacja czyta publicznym `IOPMCopyAssertionsByProcess` blokady uśpienia ekranu i wstrzymuje podbicie tylko wtedy, gdy blokada:
  - ma w nazwie „video” (Chrome „Video Wake Lock”, Firefox),
  - należy do odtwarzacza (TV, QuickTime, IINA, VLC, Infuse, Plex, mpv, Netflix, Disney+),
  - albo pochodzi z WebKitu, gdy Safari jest na pierwszym planie.

  Inne aplikacje z WebKitem (Mail, Wiadomości) już go nie wstrzymują. macOS nie mówi, czy wideo jest HDR, więc wideo SDR też je wstrzymuje.
- Ustawienia → Ekrany → „Ostatnie automatyczne wstrzymanie” pokazuje powód i godzinę ostatniej pauzy. Ikona na pasku menu jest pełna, gdy podbicie działa, i konturowa w trybie Standard lub podczas pauzy.
- Okno EDR jest pilnowane co 0,5 s: jeśli zostanie zasłonięte albo przestanie prezentować klatki, wraca na wierzch.

- Overlay wyłącza się przy `thermalState >= .serious`, na baterii poniżej 20%, przy uśpieniu ekranu lub systemu, blokadzie ekranu, wygaszaczu, przełączeniu użytkownika i podłączeniu lub odłączeniu ekranu, oraz (opcjonalnie) na baterii w ogóle. Po ustąpieniu przyczyny wraca po 5 s, żeby macOS zdążył odbudować EDR.
- Tryb 1600 wyłącza się sam (trwale) od `.fair` w górę. Pierwsze włączenie wymaga potwierdzenia w dialogu.
- Overlay to zwykłe okno procesu. Crash albo kill = okno znika. Aplikacja nie zmienia na stałe niczego poza zwykłą jasnością systemu, którą ustawia użytkownik.

### Test kolorów

Popover → **Test kolorów…**: 12 próbek (R, G, B, C, M, Y, trzy szarości, biel, dwie karnacje). **Zmierz** robi dwa zrzuty przez ScreenCaptureKit (overlay na chwilę wyłączony, potem włączony), dla każdej próbki liczy realne wzmocnienie luminancji i CIEDE2000 po wyrównaniu luminancji, czyli wyłącznie przesunięcie odcienia/nasycenia. Próbki, które nie osiągnęły oczekiwanego wzmocnienia, są oznaczone jako przycięte. Wymaga uprawnienia Nagrywanie ekranu.

## Pobieranie

Najnowszy DMG: [Releases](https://github.com/KubaCh7/MoreBright_LessNight/releases/latest). Otwórz DMG i przeciągnij aplikację do folderu **Aplikacje**.

Aplikacja nie ma podpisu Apple Developer ID ani notaryzacji, więc przy pierwszym uruchomieniu macOS ją zablokuje. Otwórz **Ustawienia systemowe → Prywatność i ochrona → Otwórz mimo to** albo wpisz:

```bash
xattr -dr com.apple.quarantine /Applications/MoreBright_ClearNight.app
```

## Aktualizacje

- Aplikacja raz na dobę (15 s po starcie, potem co godzinę sprawdza, czy minęła doba) pyta `api.github.com` o najnowsze wydanie. Wyłączysz to w Ustawienia → Ogólne → Aktualizacje. Tam jest też „Sprawdź teraz”.
- Gdy jest nowsza wersja, popover pokazuje „Zainstaluj”. Instalacja: pobranie DMG, porównanie SHA-256 z plikiem `.sha256` z tego samego wydania, montowanie, sprawdzenie bundle ID i `codesign --verify --strict`, a po zamknięciu aplikacji podmiana bundla (z rollbackiem przy błędzie) i ponowne uruchomienie.
- Działa tylko, gdy aplikacja leży w zapisywalnym folderze (np. /Applications). Z App Translocation (uruchomienie prosto z DMG) aplikacja poprosi o przeniesienie.

### Wydawanie nowej wersji

```bash
git tag v0.2.0
```

```bash
git push origin v0.2.0
```

Workflow `.github/workflows/release.yml` zbuduje aplikację z `MARKETING_VERSION` wziętym z tagu, zrobi `MoreBrightLessNight.dmg` i `MoreBrightLessNight.dmg.sha256` (stała nazwa, więc przycisk na górze README zawsze wskazuje najnowszą wersję) i opublikuje GitHub Release. Można też uruchomić go ręcznie (Actions → Release → Run workflow).

## Diagnostyka

Ustawienia → Ekrany pokazują bieżący headroom, żądane i zastosowane wzmocnienie oraz wiek ostatniej klatki overlayu (powinien być < 300 ms). Logi:

```bash
log stream --predicate 'subsystem == "app.morebrightlessnight"' --level debug
```

## Budowanie

Wymagania: macOS 14+, Xcode 16+ (projekt używa folderów synchronizowanych, `objectVersion 77`), Apple Silicon. Brak zewnętrznych zależności.

```bash
git clone <repo> && cd MoreBright_LessNight
```

```bash
open MoreBrightLessNight.xcodeproj
```

albo z terminala:

```bash
xcodebuild -project MoreBrightLessNight.xcodeproj -scheme MoreBright_ClearNight -configuration Release -derivedDataPath build build
```

```bash
open build/Build/Products/Release/MoreBright_ClearNight.app
```

Podpis jest ad-hoc (`CODE_SIGN_IDENTITY = -`). Do dystrybucji ustaw własny Team w Signing & Capabilities. Aplikacja nie jest sandboxowana, bo korzysta z prywatnego `DisplayServices.framework` (ładowanego przez `dlopen`, bez linkowania).

CI (`.github/workflows/build.yml`) buduje projekt na `macos-15` przy każdym pushu.

## Znane ograniczenia

1. **Nietestowane na realnym ekranie.** Kod powstał bez dostępu do Maca. CI potwierdza tylko kompilację. Overlay, sync z F1/F2 i test kolorów trzeba sprawdzić ręcznie na MacBooku Pro XDR.
2. **Prywatne API.** `DisplayServices` i filtr `"multiply"` nie są publiczne. Apple może je zmienić w dowolnej aktualizacji. Bez App Store.
3. **Nity to model, nie pomiar.** 500/1000/1600 to domyślny profil MacBooka Pro XDR (edytowalny w Zaawansowanych). Realną jasność decyduje macOS i ABL panelu: przy dużej powierzchni bieli 1600 nitów pełnoekranowo nie wystąpi, system przytnie do ok. 1000. Wtedy aplikacja pokaże „highlights clipped”, bo czyta bieżący headroom.
4. **Headroom rośnie z opóźnieniem.** macOS podnosi `maximumExtendedDynamicRangeColorComponentValue` dopiero po pojawieniu się treści EDR (do kilku sekund). Ostrzeżenie o clippingu pojawia się po 1,5 s stabilizacji i może chwilę mrugnąć na starcie.
5. **Skalowany jest cały zakres.** W trybie 1600 najniższe poziomy jasności są ~3× jaśniejsze niż w trybie Standard. Do ciemnych warunków przełącz na Standard (skrót ⌃⌥⌘B).
6. **Chwilowe spadki headroomu** (Cmd+Tab, przełączanie biurek, Mission Control) są przeczekiwane do 10 s. Dopiero dłuższy spadek obniża wzmocnienie. Jeśli spadek robi sam macOS, krótkie przyciemnienie wciąż może być widoczne, bo kompozytor obcina obraz do realnego headroomu.
7. **Tabela transferu koliduje z innymi aplikacjami, które ją zmieniają** (f.lux, Gamma Control, BetterDisplay, Lunar, BrightIntosh). Używaj jednej naraz. Test kolorów (zrzut ekranu) nie widzi podbicia tabelą transferu: do pomiaru przełącz na nakładkę.
8. **Zmiana jasności suwakiem to prawdziwa zmiana jasności macOS**, więc Vorsaint może pokazać swoją animację. To jego reakcja, nie nasz HUD.
9. **Koszt energii.** Overlay prezentuje 5 klatek/s (1×1 piksel, pomijalne dla GPU), WindowServer komponuje multiply na całym ekranie, a panel świeci mocniej. Bateria schodzi wyraźnie szybciej.
10. **Test ΔE zależy od ScreenCaptureKit.** Na macOS 14 SCK zwykle zwraca SDR (wartości przycięte do 1.0), więc pomiar nie zobaczy boostu i UI to jawnie zgłosi. Na macOS 15+ używany jest `captureDynamicRange = .hdrLocalDisplay`. ΔE liczone jest przy założeniu prymarów sRGB w zrzucie. Jeśli system odda linear P3, wartości ΔE będą lekko przesunięte, ale „0 = brak przesunięcia” nadal obowiązuje.
11. **Ekrany zewnętrzne.** Ekrany bez EDR są oznaczone jako niewspierane. Zewnętrzne ekrany z EDR, które nie obsługują `DisplayServices`, mają suwak sterujący siłą overlayu (0% = bez podbicia, 100% = wybrane maksimum).
12. **Suwak w stylu Centrum sterowania jest własnym widokiem**, bo natywny `Slider` nie ma tego wyglądu. Dla VoiceOver i klawiatury ma `accessibilityRepresentation` w postaci standardowego `Slider` oraz obsługę strzałek.
13. **Aktualizacje bez Developer ID.** Weryfikacja opiera się na HTTPS do GitHuba i SHA-256 z tego samego wydania. Chroni to przed uszkodzonym pobraniem, ale nie przed kimś, kto przejmie repozytorium lub konto. Prawdziwa ochrona wymaga Developer ID i sprawdzania Team ID (albo Sparkle z kluczem EdDSA).
14. **Uprawnienie Nagrywanie ekranu znika po każdej aktualizacji**, bo przy podpisie ad-hoc macOS wiąże je z hashem binarki. Dotyczy tylko testu kolorów.
15. **Skrót globalny** to jedna z kilku gotowych kombinacji (⌃⌥⌘B / L / ↑). Brak nagrywarki dowolnego skrótu.
16. **Wykrywanie wideo to heurystyka.** Aplikacje „caffeine” (np. Amphetamine) są ignorowane, ale przeglądarka trzymająca blokadę ekranu z innego powodu (np. WebRTC) też wstrzyma podbicie. W razie problemów wyłącz przełącznik.
