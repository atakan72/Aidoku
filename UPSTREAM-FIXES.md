# Upstream-Fixes für Aidoku

Jeder Fix hat einen eigenen Branch im Fork `atakan72/Aidoku`, frisch von Upstream `main` (`d30cb17`).
Ablauf: in der Nightly testen → hier abhaken → PR über den Compare-Link öffnen (geht auch am Handy im Browser).
PRs über den Tag verteilt öffnen (siehe Takt unten).

| # | Fix | Branch | Review | Getestet | PR |
|---|-----|--------|--------|----------|----|
| 1 | #1162 Lücken-Modus springt auf Seite 1 | `fix-webtoon-gap-page` | ✅ | ✅ | #1174 |
| 2 | #809 Absturz, wenn ein Kapitel nicht lädt | `fix-reader-failed-chapter-crash` | ✅ | ✅ | #1178 |
| 3 | Falsche Seiten nach Kapitelwechsel + Einstellung | `fix-reader-preload-chapter` | ✅ (2. Runde) | ✅ | #1176 |
| 4 | #281 Unscharfe Cover nach Spaltenänderung | `fix-cover-resolution-row-count` | ✅ | ✅ | #1177 |
| 5 | Schieberegler im Lücken-Modus landet daneben | `fix-webtoon-gap-slider` | ✅ | ✅ | #1175 |
| 6 | #808 Verlauf mit älterem Datum landet unter „Heute“ | `fix-history-added-dates` | ✅ (4 Runden) | ✅ | ☐ |
| 7 | #1159 Heruntergeladene Kapitel: kein Weiter, falsche Sortierung | `fix-downloaded-chapters-order` | ✅ | – (nicht testbar) | #1179 |
| 8 | #411 Doppelte AniList-Einträge | `fix-reader-mark-completed-once` | ✅ | – (nicht testbar) | #1180 |
| 9 | Nächstes Kapitel lädt nach fehlgeschlagenem Vorladen (Captcha) nie | `fix-reader-retry-failed-preload` | ✅ (2 Runden) | ✅ | #1181 |

Alle acht sind in der Nightly `feature/page-translation` enthalten (ab build-105).

**Reihenfolge und Takt:** 3–4 PRs pro Tag, morgens bzw. über den Tag verteilt:

| Tag | PRs |
|---|---|
| 1 | Fix 1 (#1162, 8 Zeilen) → Fix 5 (Slider, 2) → Fix 3 (Kapitelwechsel, 11) → Fix 4 (#281 Cover, 20) |
| 2 | Fix 2 (#809 Absturz) → Fix 7 (#1159) → Fix 8 (#411) → Fix 6 (#808 Verlauf, der größte) |

Tag 1 ist komplett getestet. Fix 7 und 8 sind nur geprüft (kein Testfall). Die Triage-Liste unten kann jederzeit an Skitty gehen.

Bereits offen: #1172 (Übersetzung) und #1173 (Web-Login, noch ohne Kommentare). Alle Fix-Branches lassen sich konfliktfrei mit #1173 zusammenführen.

### #1173: Web-Login aus dem Reader (nachgebessert, gepusht)

Zwei Commits auf `reader-web-login` (landen automatisch im PR), in der Nightly getestet (build-107/109, Quelle Comix):
- Nach dem Login bekommt die Quelle die Meldung des Login-Settings (z. B. Comix: `verify`), wie beim Login über die Einstellungen. Vorher kannte die Quelle das neue Cookie erst nach einem Neustart.
- Das Login-Fenster wird nur einmal geschlossen und das Kapitel nur einmal neu geladen, auch wenn die Quelle den Login mehrmals bestätigt.

### #1172: kleinerer Bild-Cache (nach Amox' Feedback, gepusht)

Commit `e7f6f7d` auf `page-translation-core` (landet automatisch im PR):
- Cache der fertig übersetzten Seitenbilder 150 MB → 40 MB.
- Erkannter Text + Übersetzungen bleiben für alle Seiten im Speicher (klein). Fliegt ein Bild aus dem Cache, wird es nur neu gezeichnet, kein neues OCR und keine neue Übersetzung.
- Cache-Schlüssel nutzt jetzt die Pixelgröße (vorher Punkte; hochskalierte Bilder hatten dieselbe Punktgröße).

In der Nightly (`cd0edb6`): 40 MB + Pixel-Schlüssel. Den Text-Speicher gibt es dort schon dauerhaft über `PageTranslationStore` (Festplatte, 30 Tage).

**Testen (Nightly):** Kapitel mit Übersetzung lesen, weit vor- und zurückblättern. Zurück auf früheren Seiten erscheint die Übersetzung sofort (kurzes Neuzeichnen), ohne erneutes „Übersetze…“. Auf dem iPad mit Upscaling: Text sitzt an der richtigen Stelle.

**Discord an Amox (Vorschlag):**
```
shrunk the image cache to 40mb and it keeps the translated text for every page now, so evicted pages just get redrawn, the disk store from my fork comes as its own pr later
```

---

## 1. #1162: Seitenzahl springt in der Lücke auf Seite 1

**Testen (Nightly):**
1. Kapitel öffnen, Lesemodus „Fortlaufend mit Lücken“ (continuous with gaps).
2. Langsam scrollen, sodass die schwarze Lücke zwischen zwei Seiten in der Bildschirmmitte ist.
3. Erwartet: Die Seitenanzeige bleibt auf der Seite darüber (z. B. 15), nicht „1“.
4. Gegenprobe: Modus „Webtoon“ (ohne Lücken) verhält sich wie vorher. Schieberegler zeigt beim Ziehen keine „1“ mehr.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-webtoon-gap-page

**PR-Titel:** `fix(reader): don't jump to page 1 in the gap between pages`

**PR-Text:**
```
Fixes #1162

In the continuous with gaps mode, the point in the middle of the screen can land in the 15pt gap between two pages. `indexPathForItem` returns nil there, which fell back to row 0, so the page counter showed page 1. With infinite scrolling, the same nil also made the reader think it had moved to the previous chapter.

When the point is in a gap, it now looks up the page right above it (the gap is scaled with the zoom). Webtoon mode has no gap, so nothing changes there.
```

---

## 2. #809: Absturz, wenn ein Kapitel nicht lädt

**Ursache:** Lädt ein Kapitel nicht, behielt der Seiten-Reader die Seiten des vorherigen Kapitels, während `viewModel.pages` leer war. Im Doppelseiten-Layout (Standard „auto“ im Querformat/iPad) baute das Umblättern dann den ungültigen Bereich `actualPage...0` → Absturz. Nebenbei wurde das fehlgeschlagene Kapitel als gelesen markiert.

**Testen (Nightly):** Am einfachsten mit einer Quelle, die gerade nicht erreichbar ist (oder Flugmodus bei einem nicht heruntergeladenen Kapitel).
1. Lesemodus Seiten (links→rechts oder rechts→links), Seitenlayout „Doppelseite“ oder iPad/Handy quer.
2. Ein Kapitel öffnen, das lädt. Dann über die Kapitelliste im Reader ein Kapitel wählen, das **nicht** lädt.
3. Fehlermeldung bestätigen, dann wischen und den Schieberegler benutzen.
4. Erwartet: kein Absturz. Der Reader zeigt die Übergangsseiten („Weiter: …“), darüber kommt man zum nächsten/vorherigen Kapitel.
5. Das fehlgeschlagene Kapitel ist danach **nicht** als gelesen markiert.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-reader-failed-chapter-crash

**PR-Titel:** `fix(reader): show the transition pages when a chapter fails to load`

**PR-Text:**
```
Fixes #809

When a chapter failed to load, the paged reader kept the previous chapter's page controllers while `viewModel.pages` was empty. Turning the page or using the slider in the double page layout then built the range `actualPage...0` and crashed. The failed chapter also got marked as read, since `totalPages` was 0.

The reader now handles zero pages (the old todo): it shows only the transition pages of the failed chapter, so you can still move to the previous or next chapter. Reusing the adjacent chapter's pages is skipped when either chapter has no pages, and a chapter with no pages isn't marked as completed.

Most of the diff in `loadChapter` is re-indentation from removing the empty check (hiding whitespace makes it easier to read).
```

---

## 3. Falsche Seiten nach Kapitelwechsel + Einstellungsänderung (kein Issue)

**Ursache:** `ReaderPagedViewModel.loadPages` hat die Seiten des alten Kapitels unter dem **neuen** Kapitel zwischengespeichert (`preloadedChapter = chapter`). Seit 2022 so drin. Außerdem wurde `viewModel.chapter` beim Wechsel in ein vorgeladenes Kapitel nicht aktualisiert, und im Webtoon-Modus blieb nach dem Weiterscrollen ein leerer Cache-Eintrag stehen.

**Testen (Nightly):**
1. Kapitel A öffnen (Seiten- oder Webtoon-Modus).
2. Über die Kapitelliste im Reader zu einem weiter entfernten Kapitel X wechseln (nicht das direkt nächste).
3. Eine Reader-Einstellung ändern, z. B. „Ränder zuschneiden“ oder Upscaling an/aus, oder den Lesemodus.
4. Vorher: Der Reader zeigte plötzlich wieder die Seiten von Kapitel A. Erwartet jetzt: Kapitel X bleibt.
5. Webtoon-Modus mit Endlos-Scrollen: ins nächste Kapitel weiterscrollen, dann eine Einstellung ändern. Vorher: leerer Reader. Erwartet jetzt: Kapitel lädt normal.
6. Gegenprobe: normal ins nächste Kapitel wischen, Einstellung ändern, zurück ins vorige Kapitel wischen → jeweils die richtigen Seiten.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-reader-preload-chapter

**PR-Titel:** `fix(reader): cache the previous chapter's pages under the right chapter`

**PR-Text:**
```
When switching to a chapter that wasn't preloaded (e.g. from the chapter list), `loadPages` cached the outgoing chapter's pages as `preloadedChapter = chapter`, which is the new chapter. Changing a setting that reloads the chapter afterwards (crop borders, upscaling, reading mode, dictionary, ...) then hit the preloaded branch and showed the previous chapter's pages.

Now `chapter` is set in both branches, so it always matches `pages`, and the outgoing pages are cached under the chapter they belong to (not when the same chapter is reloaded). The webtoon view model also clears `preloadedChapter` together with `preloadedPages` and only keeps image pages, so reloading a chapter you scrolled into no longer shows an empty reader.
```

---

## 4. #281: Unscharfe Cover nach Änderung der Spaltenzahl

**Ursache:** Bei Änderung der Spaltenzahl wird nur das Layout neu berechnet. Die Zellen werden größer, die Cover bleiben aber in der alten, kleineren Auflösung heruntergerechnet.

**Testen (Nightly):**
1. Einstellungen → Aussehen → oben bei den drei Bildern „Custom“ wählen, dann erscheint „Portrait Rows“. Auf 5 (oder mehr) stellen.
2. App schließen und neu öffnen, Bibliothek ansehen.
3. Spalten auf 2 stellen und zurück zur Bibliothek.
4. Vorher: Cover unscharf. Erwartet jetzt: Cover werden scharf nachgeladen (kurzes Überblenden).
5. Gegenprobe: Drehen ins Querformat, Suche/Quellen-Ansicht sehen normal aus.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-cover-resolution-row-count

**PR-Titel:** `fix: reload covers at a higher resolution when grid cells get bigger`

**PR-Text:**
```
Fixes #281

Covers are downsampled to the cell width when they load. Changing the row count only invalidates the layout, so the cells grow but keep the smaller image, which looks blurry.

The grid cell now remembers the width it downsampled for and reloads the cover when it becomes wider. Shrinking keeps the current image.
```

---

## 5. Schieberegler im Lücken-Modus landet daneben (kein eigenes Issue, evtl. #353)

**Ursache:** `getHeightFor` im Webtoon-Layout zählt nur die Seitenhöhen, nicht die 15-pt-Lücken. Der Schieberegler landet dadurch pro Seite 15 pt zu hoch und erreicht das Kapitelende nie ganz.

**Testen (Nightly):**
1. Lesemodus „Fortlaufend mit Lücken“, langes Kapitel (viele Seiten).
2. Schieberegler ganz nach rechts/unten ziehen → das Kapitelende wird erreicht.
3. Auf eine Seite in der Mitte ziehen → die angezeigte Seite passt zur Zahl im Regler.
4. Gegenprobe: Webtoon-Modus (ohne Lücken) verhält sich wie vorher.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-webtoon-gap-slider

**PR-Titel:** `fix(reader): include the gaps between pages when using the slider`

**PR-Text:**
```
In the continuous with gaps mode, the slider worked out the chapter's position and height from the page heights only, without the 15pt gap after each page. So it landed further up the more pages came before, and couldn't reach the end of the chapter.

`getHeightFor` now includes the gap after each page, the same way `prepare()` lays them out. Webtoon mode has no gap, so nothing changes there.
```

---

## 6. #808: Verlauf mit älterem Datum landet unter „Heute“

**Ursache:** Kommt neuer Verlauf dazu, hat der Verlaufs-Tab einfach die N neuesten Einträge nachgeladen, in der Annahme, neuer Verlauf sei immer „jetzt“. Verlauf mit älterem Datum (Sync von Komga/Kavita/Suwayomi) oder Kapitel, die schon gelesen waren, erzeugten so doppelte Einträge unter „Heute“. Außerdem verrutschte die Seitenzählung, beim Weiterscrollen fehlten dann Einträge. Nach einem Neustart war alles richtig.

**Testen (Nightly):**
1. Bei einer Manga ein paar Kapitel lesen bzw. als gelesen markieren, dann im Verlaufs-Tab nachsehen (Eintrag mit z. B. „+3“).
2. In der Manga mehrere Kapitel auswählen, von denen einige schon gelesen sind und einige nicht, und „Als gelesen markieren“.
3. Vorher: im Verlauf unter „Heute“ doppelte Einträge bzw. eine zu hohe „+N“-Zahl, andere Einträge fehlten beim Runterscrollen. Erwartet jetzt: richtige Zahl, keine Duplikate, App-Neustart ändert nichts mehr.
4. Mit Komga/Kavita (falls vorhanden): Serie mit Lesefortschritt von gestern zur Bibliothek hinzufügen → Eintrag erscheint unter „Gestern“.
5. Gegenprobe: Kapitel lesen → steht oben unter „Heute“; Verlauf löschen und Suche funktionieren wie vorher; lange nach unten scrollen lädt weiter.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-history-added-dates

**PR-Titel:** `fix(history): add new history entries under the day they were read`

**PR-Text:**
```
Fixes #808

When history was added or updated, the history tab fetched the newest N history rows and appended them, assuming new history is always the newest. History synced from a page tracker has older dates, and `addHistory` also posts chapters that were already read, so the tab added duplicate entries to today and the pagination offset drifted (some entries were skipped when loading more), until the app was restarted.

Now it fetches the history of exactly the posted chapters, replaces their existing entries, and adds them under the day they were read. Entries older than what's loaded are left for the next page, so the offset stays in step with the loaded rows. Loads, fetches and the reset now wait for each other, so they don't overwrite each other's entries.
```

---

## 7. #1159: Heruntergeladene Kapitel ohne „Weiter“ und falsch sortiert

**Ursache:** Kapitel, die heruntergeladen sind, aber von der Quelle nicht mehr gelistet werden, stehen im eigenen Abschnitt „Heruntergeladene Kapitel“. Öffnet man eins, bekam der Reader trotzdem die Kapitelliste der Quelle, in der es gar nicht vorkommt. Darum gab es kein nächstes/vorheriges Kapitel. Außerdem war der Abschnitt immer absteigend sortiert, egal welche Richtung eingestellt ist.

**Testen (Nightly):** Braucht eine Manga mit diesem zweiten Abschnitt (z. B. Kapitel herunterladen, deren Quelle sie später nicht mehr listet, oder eine Quelle wechseln/umziehen).
1. Im Abschnitt „Heruntergeladene Kapitel“ ein Kapitel öffnen, bis zum Ende lesen/wischen → das nächste heruntergeladene Kapitel kommt (vorher: Ende).
2. Sortierrichtung umstellen (auf-/absteigend) → der Abschnitt dreht sich mit.
3. Gegenprobe: Kapitel aus der normalen Liste öffnen → Weiter/Zurück wie bisher.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-downloaded-chapters-order

**PR-Titel:** `fix: read the chapters of the downloaded section in order`

**PR-Text:**
```
Fixes #1159 (the part about reading them in order and the sort direction)

Opening a chapter from the separate downloaded chapters section passed the source's chapter list to the reader, which doesn't contain that chapter, so there was no next or previous chapter. That section also always stayed in descending order.

The reader now gets the downloaded section's chapters when one of them is opened, and the section follows the ascending/descending setting like the main list. Merging the two sections (the other part of the issue) isn't part of this.
```

---

## 8. #411: Doppelte AniList-Einträge (Teil davon)

**Ursache:** Am Kapitelende meldet der Webtoon-Reader (und der Text-Reader) „letzte Seite erreicht“ manchmal zweimal direkt hintereinander, z. B. wenn das Scrollen genau auf der letzten Seite stoppt. Jede Meldung prüft in einem eigenen Hintergrund-Kontext, ob das Kapitel schon gelesen ist. Beide sehen „noch nicht“, bevor eine gespeichert hat, und schicken beide ein Update an AniList/MAL. Das passt zu den Meldungen („nur im Webtoon-Reader“). Das Wechseln aus der App (#628) erklärt das nicht unbedingt, darum „Related to“.

**Testen (Nightly):**
1. Manga mit AniList-Tracking, Lesemodus Webtoon.
2. Ein Kapitel bis ganz unten lesen, am Ende ein paar Mal kurz scrollen.
3. Auf anilist.co in der Aktivität nachsehen: nur ein Eintrag für das Kapitel.
4. Gegenprobe: Kapitel wird als gelesen markiert, „Nach dem Lesen löschen“ löscht weiterhin, Seiten-Modus wie vorher.

**Compare-Link:** https://github.com/Aidoku/Aidoku/compare/main...atakan72:Aidoku:fix-reader-mark-completed-once

**PR-Titel:** `fix(reader): only mark a chapter as read once while reading`

**PR-Text:**
```
Related to #411

The webtoon and text readers can report the last page twice at once, e.g. when scrolling stops on it (`setCurrentPage` and `checkInfiniteLoad` both end up in `setCompleted`). Each call starts `addHistory`, which checks `completed` in its own background context, so both see the chapter as unread before either saves and both send the chapter to the trackers. That fits the duplicate AniList activity people mostly see in the webtoon reader.

The reader now remembers which chapters it already marked while it's open and only marks the rest, so trackers get one update per chapter. Duplicates found later are still marked, and delete after reading queues the chapter once.
```

---

## Issues, die Skitty schließen könnte (Triage)

Die Commits wurden im Upstream-Verlauf geprüft.

| Issue | Warum schließbar | Beleg |
|---|---|---|
| #1093 Sortierung/Filter nach Backup weg | gefixt | `02abafc`, `e697d09` (seit v0.9.1) |
| #924 Rote Download-Badges verschwinden | gefixt | `5b54f13` „related to #924“ (v0.8.2), Skitty hat nachgefragt, 9 Monate keine Antwort |
| #636 Zoom ruckelt auf Übergangsseiten | wahrscheinlich gefixt | `6a121c8`, Melder schrieb „seems to be fixed(?)“ |
| #401 Tracker-Formular falsch positioniert | keine Rückmeldung | Skitty kann es nicht nachstellen, Rückfrage seit 16 Monaten unbeantwortet |

Ebenfalls auffällig:
- #1164 überschneidet sich mit #670/#669 (Textseiten im Webtoon-Modus). Nur der Teil zum Seitenmodus ist neu.
- Bei #716, #677, #242, #353, #319 und #309 lohnt sich eine Bitte um einen erneuten Test, bevor man sie schließt.
- #685 (Upscaler ignoriert lange Bilder) passiert so absichtlich (`UpscaleProcessor.swift:27`). Das ist eher ein Feature-Wunsch.

---

## Geprüft und zurückgestellt

- #842 (Refresh-Anzeige verdeckt Auswahl-Leiste): nur iOS < 26, nicht testbar.
- #1164 (Textseiten abgeschnitten): größerer Umbau in zwei Readern, braucht eine Quelle mit gemischten Text-/Bildseiten.
- #1167, #1160: haben schon PRs von anderen (#1168, #1161). #1093: von Skitty bereits gefixt.
- #825: laut Skitty nur mit UIKit-Umbau der Manga-Ansicht lösbar.
- #676, #300, #235, #740: nur mit den Videos der Melder nachvollziehbar (bzw. iPad/iPadOS 16), Fix wäre geraten.
- #124 / #168 (MangaUpdates / Kitsu): neue Tracker, brauchen erst Login mit Benutzername/Passwort. Größeres Projekt für später.

Notizen liegen auf dem Branch `notes` (ohne CI-Build).
