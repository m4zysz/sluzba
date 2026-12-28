# Łapankowi z Excela

Jeden skoroszyt SharePoint zawiera karty nazwane np. `służby luty 2027`.
Nazwa pliku i kolejność kart są dowolne. Zmiana roku w ustawieniach grafiku
przełącza import na karty z wybranego roku.

| Kolumna | Zawartość | W grafiku |
| --- | --- | --- |
| A | Numer dnia od 1 do ostatniego dnia miesiąca | Data z nazwy karty i numeru dnia |
| B | Pełna polska nazwa dnia tygodnia | Sprawdzenie daty |
| C | Nieetatowy dowódca sekcji | D |
| D | Nieetatowy dyżurny SSK | PA |
| E | Ratownik | RAT, tylko obsada pojazdów |
| F | Opcjonalny numer zmiany 1–3 | Sprawdzenie cyklu służb |

Aplikacja sprawdza poprawność całego miesiąca. Kartę w trakcie przygotowania
sprawdzi ponownie przy następnym odczycie. Import wypełnia puste pola.
Korekty i usunięcia są przenoszone, jeśli pole nadal zawiera poprzednią
wartość wpisaną przez import. Zamknięty miesiąc, brak karty lub błąd pobierania
pozostawia grafik bez zmian. Ręczne usunięcie zaimportowanego wpisu obowiązuje,
dopóki źródło nie zostanie wyczyszczone.

## Konfiguracja w projekcie SŁUŻBA

1. Zapisz link udostępniania jako sekret funkcji Edge `LAPANKA_URL`. Link
   musi umożliwiać pobranie z serwera bez interaktywnego logowania. Po zmianie
   pliku lub wygaśnięciu linku zaktualizuj sekret. Nie umieszczaj adresu w repozytorium.
2. Wdróż funkcję `lapanka` z tego katalogu. Zostaw włączoną weryfikację JWT.
   Funkcja dodatkowo wymaga jednorazowego identyfikatora zlecenia z bazy.
3. Uruchom `db/lapanka.sql` w projekcie aplikacji. Adres funkcji i klucz
   publiczny odpowiadają konfiguracji w `index.html`. Harmonogram
   `sluzba-lapanka` działa w 7. i 37. minucie każdej godziny.
4. Wybierz **Administrator → Grafik i pliki → Łapankowi z Excela → Pobierz teraz**.
   Ręczne odświeżenie jest dostępne raz na minutę. Wynik widać w tym samym panelu.
   Żeby wstrzymać cykliczne odczyty, wyłącz zadanie `sluzba-lapanka` w Supabase Cron.

## Testy

- `deno test --allow-env=SUPABASE_URL tests/lapanka_test.js` sprawdza syntetyczne skoroszyty bez połączenia z SharePoint. Uruchamiaj poza środowiskiem funkcji, bez ustawionego SUPABASE_URL.
- `node tests/lapanka_db.mjs` wymaga pakietu `@electric-sql/pglite`. Tworzy tymczasową bazę w pamięci, z lokalnymi odpowiednikami harmonogramu i żądań HTTP.
- `python3 -m unittest discover -s tests` sprawdza między innymi synchronizację w przeglądarce.
