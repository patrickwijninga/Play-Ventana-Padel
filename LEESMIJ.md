# Ventana – installeren via Xcode (Mac mini)

**Werking:** de iPhone filmt doorlopend, maar houdt alleen de laatste 3 minuten vast.
Op de Watch houd je de score bij. Tik je op ⭐ **Rally**, dan bewaart de iPhone alleen die rally:
in de app (knop 🎞) en in je Foto's. De rest wordt automatisch weggegooid.

- Tik je ⭐ binnen 12 s **na** een punt, dan krijg je de rally die bij dat punt hoorde.
- Tik je ⭐ **voordat** je het punt invoert, dan krijg je de beelden van het laatste punt tot nu.
- Een clip duurt minimaal 8 en maximaal 45 seconden (aan te passen in `MatchModel.swift`).

## 1. Project aanmaken
1. Open Xcode › **File › New › Project…** › tabblad **watchOS** › **App** › Next.
2. Product Name: `Ventana`. Team: je Apple ID (staat die er niet, kies dan **Add Account…**).
   Organization Identifier: `nl.patrickwijninga`.
   Kies **Watch App with New Companion iOS App**. Interface **SwiftUI**, taal **Swift**.
3. Sla het project op, bijvoorbeeld in `~/Developer`.

## 2. Bestanden erin zetten
1. Links zie je twee mappen: **Ventana** (iPhone) en **Ventana Watch App**.
2. Verwijder in **beide** mappen `ContentView.swift` en het `…App.swift`-bestand
   (rechtsklik › Delete › Move to Trash).
3. Sleep alle bestanden uit de map `iPhone/` naar de map **Ventana**.
   Zet een vinkje bij *Copy items if needed* en bij target **alleen Ventana**.
4. Sleep alle bestanden uit de map `Watch/` naar **Ventana Watch App**.
   Zet een vinkje bij target **alleen Ventana Watch App**.
   Bij beide mappen gaan de `.xcstrings`-bestanden gewoon mee: dat zijn de vertalingen.

**Tweetalig.** De app is in het Engels geschreven, met een Nederlandse vertaling in de `.xcstrings`-bestanden.
Staat je iPhone in het Nederlands, dan zie je Nederlands; anders Engels.
Zie je ondanks een Nederlandse iPhone toch Engels, ga dan in Xcode naar het project (bovenste blauwe icoon) › tabblad **Info** › **Localizations** › **+** › **Dutch**, en vink de bestanden aan.
Vul de teksten onder *Privacy - …* hieronder in het Engels in; de Nederlandse versie staat in `InfoPlist.xcstrings`.

## 3. Instellingen
**Bij beide targets**, onder Build Settings (zoek in het zoekveld):
- `Default Actor Isolation` → **nonisolated** (staat deze instelling er niet, sla hem dan over)
- `Swift Language Version` → **Swift 5**

**Target Ventana (iPhone)**, tabblad **Info**. Voeg met de + deze regels toe, met deze Engelse tekst:
- *Privacy - Camera Usage Description*: `Used to film your rallies`
- *Privacy - Microphone Usage Description*: `Records sound with your clips`
- *Privacy - Photo Library Additions Usage Description*: `Saves your rally clips to Photos`

Voeg bij **Target Ventana (iPhone)** ook toe: *App Uses Non-Exempt Encryption* = **NO**.
De app gebruikt alleen de versleuteling van iOS zelf. Met deze regel vraagt TestFlight er niet bij elke upload naar.

**Target Ventana Watch App**:
- Tabblad **Signing & Capabilities** › **+ Capability** › **HealthKit**
- **+ Capability** › **Background Modes** › vink **Workout processing** aan
- Tabblad **Info**, voeg toe:
  - *Privacy - Health Share Usage Description*: `Shows your heart rate while you play`
  - *Privacy - Health Update Usage Description*: `Saves your padel session as a workout`

## 4. Op je iPhone en Watch zetten
1. Zet op de iPhone **Ontwikkelaarsmodus** aan: Instellingen › Privacy en beveiliging. Daarna herstart de iPhone.
2. Sluit de iPhone met een kabel aan op de Mac mini.
3. Kies bovenin Xcode het schema **Ventana** en je iPhone, en druk op ▶︎.
   Krijg je de melding "Untrusted Developer"? Ga dan op de iPhone naar Instellingen › Algemeen › VPN en apparaatbeheer › vertrouw je Apple ID.
4. Kies daarna het schema **Ventana Watch App** en je Watch, en druk op ▶︎.
   De eerste keer vraagt de Watch ook om ontwikkelaarsmodus. Dat staat op de Watch onder Instellingen › Privacy en beveiliging.

Met een gratis Apple ID werkt de app 7 dagen; daarna druk je in Xcode opnieuw op ▶︎.

## Op de baan
- Zet de iPhone **liggend** achter het glas, op een statief of klem, met een powerbank.
  De app moet open blijven; het scherm blijft vanzelf aan.
- Druk op de iPhone op **Start**. De buffer loopt dan.
- Open Ventana op de Watch. Bij het eerste punt start de training vanzelf, zodat de app actief blijft.
- Veeg op de Watch naar links voor golden point aan/uit, training stoppen en een nieuwe wedstrijd.
- Is de iPhone even buiten bereik van de Watch? Dan gaan punten en ⭐ in een wachtrij.
  Ze worden alsnog op de juiste tijd geknipt, zolang dat moment nog in de buffer van 3 minuten zit.

## Wijzigingen (14 december 2026)
Deze versie is niet gecompileerd; dat kan alleen in Xcode. Krijg je foutmeldingen, plak ze dan bij Claude.

- **Geen dubbele punten of clips meer.** Elk bericht van de Watch heeft een uniek id. Komt een bericht twee keer aan, dan slaat de iPhone het tweede over. Twee keer ⭐ voor dezelfde rally levert één clip op, en die komt maar één keer in Foto's.
- **Een eerlijke melding op de Watch.** Na ⭐ staat er eerst "⭐ Wordt bewaard…". Als de clip klaar is, stuurt de iPhone "✅ Rally bewaard" (Watch tikt ‘succes’) of de foutmelding (Watch tikt ‘fout’).
- **Onderbrekingen zijn zichtbaar.** Bij een telefoontje, een andere camera-app of oververhitting staat er "Onderbroken" met de reden, in plaats van "Buffer loopt". De beelden tot dat moment blijven bruikbaar.
- **Warmte.** Wordt de iPhone warm, dan filmt hij met 20 of 15 beeldjes per seconde, zodat iOS de camera niet uitzet. Er komt een melding bij.
- **Het scherm gaat op zwart.** Na 30 seconden zonder aanraking wordt het scherm zwart en zo donker mogelijk. De buffer loopt gewoon door. Tik om terug te gaan. De tijd stel je in met `dimAfter` in `PhoneView.swift`.
- **Geluid.** Bij de overgang tussen de stukjes van 4 seconden gaat geen geluid meer verloren. Vroeger kon je daar een tikje horen.
- **Een ⭐ na Stop werkt nog.** Komt een ⭐ uit de wachtrij binnen nadat je op Stop drukte, dan wordt de clip toch geknipt, zolang het moment in de buffer zit.
- **De score blijft bewaard.** De stand op de Watch overleeft een herstart van de app.

### Testen
1. Druk op Start en speel 30 s geluid af, bijvoorbeeld muziek. Druk op ⭐ en luister of de clip zonder tikjes is.
2. Druk twee keer snel op ⭐. Er hoort één clip in de lijst te staan, en één in Foto's.
3. Bel jezelf tijdens het opnemen. Er moet "Onderbroken" komen, en na het ophangen weer "Buffer loopt".
4. Sluit de Watch-app geforceerd af en open hem weer. De score moet er nog staan.

## App-icoon (map `Logo/`)
1. Open in Xcode links **Assets** in de map **Ventana**, en klik op **AppIcon**.
2. Sleep `AppIcon-iPhone-1024.png` op het vak *Any Appearance*.
3. Doe hetzelfde bij **Ventana Watch App** › **Assets** › **AppIcon**, met `AppIcon-Watch-1024.png`.
   De Watch knipt het icoon zelf rond; daarom staat het teken daar iets kleiner.

De SVG-bestanden zijn het Λ°-teken als vector, voor als je het elders nodig hebt.

## Grote update (19 december 2026)
Niet gecompileerd; dat kan alleen in Xcode. Bouw **beide** schema's opnieuw: eerst "Ventana" op de iPhone, dan "Ventana Watch App" op de Watch. Krijg je foutmeldingen, plak ze bij Claude.

- **Watch over het hele scherm.** Twee grote teamvakken (tik = punt), punten zo groot als past, games eronder. Onderin één rij: ↩︎, ⭐ en VAR, tot in de hoeken. De setstand staat naast de klok. Veeg naar links voor de instellingen.
- **Wie serveert.** Bij *Start wedstrijd* vraagt de Watch wie begint. Een groen bolletje staat bij het team dat serveert; dat wisselt vanzelf per game en in de tiebreak. Fout gekozen? *Wissel serveerder* op de instellingenpagina.
- **Namen.** Vul op de iPhone bij Instellingen › Spelers de teamnamen in. Ze staan dan op de Watch en op het scorebord in de clips.
- **Scorebord in de video.** Zoals op tv: twee regels met naam, serveerbolletje, sets, games en punten. Plus TIEBREAK of STAR POINT als dat speelt.
- **Lange rally's vanzelf.** Duurt het van punt tot punt langer dan 40 s (instelbaar 20–90 s), dan bewaart de iPhone die rally zelf. Let op: de pauze tussen twee punten telt mee, dus een lange pauze geeft ook een "lange rally".
- **Wedstrijden en statistieken.** Nieuwe knop (grafiekje) op de iPhone: per wedstrijd de uitslag, gewonnen punten, breakpoints, setpoints, matchpoints, langste reeks, duur en tijd per punt.
- **Hoogtepuntenfilm.** In een wedstrijd: *Hoogtepuntenfilm maken* plakt alle rally's achter elkaar, zet hem in Foto's en je kunt hem delen.

### Testen
1. Vul twee namen in op de iPhone. Open de Watch-app: de namen staan in de vakken.
2. Tik *Start wedstrijd* (veeg naar links), kies wie serveert. De iPhone moet gaan filmen.
3. Speel een paar games. Het groene bolletje wisselt na elke game.
4. Druk ⭐ na een punt. De clip heeft het scorebord linksboven en het logo rechtsboven.
5. Wacht 45 s tussen twee punten. Er komt vanzelf een clip met het label "Lange rally".
6. Open Wedstrijden, kies de wedstrijd, controleer de cijfers en maak de hoogtepuntenfilm.

## Update 21 december 2026 (build 5)
Niet gecompileerd; dat kan alleen in Xcode. Bouw **beide** schema's opnieuw. Krijg je foutmeldingen, plak ze bij Claude.
Back-up van de vorige versie: `_backup/voor-update-2026-12-21.tgz`.

- **Teams en spelers** (tandwiel › Teams en spelers). Per team een plek **Links** en **Rechts**. Tik op een plek: typ een nieuwe naam of kies uit de suggesties (wie vaak met je teamgenoot speelt staat bovenaan, dan wie je vaak en het laatst speelde). Kies je iemand die al ergens staat, dan ruilen ze.
- **Partners wisselen.** Eén knop loopt de drie indelingen af (AB–CD, AC–BD, AD–BC). Onder de knop zie je welke indeling volgt. Wie "Dit ben ik" heeft aangevinkt blijft bij Wij; voorkeurskanten blijven waar het kan.
- **Naam op het scorebord.** Standaard de achternaam in hoofdletters, per speler aan te passen. Het scorebord toont "LINKS / RECHTS" op één regel; de volgorde is de positie.
- **Agenda-spelers** komen nu ook in de spelerslijst en op de juiste plekken.
- **Nieuw scorebord in Premier Padel-stijl.** Smal lettertype, afgeronde sets in witte vakjes, lopende set grijs, punten rood, geel serveerballetje. Lange namen worden eerst kleiner gezet en pas als laatste afgekapt (vroeger na 14 tekens).
- **Hele wedstrijd filmen** (tandwiel › Hele wedstrijd). Bewaart alle beelden vanaf *Start wedstrijd*. Na afloop: Wedstrijden › de wedstrijd › *Hele wedstrijd opslaan*, met de live stand in beeld, ook in Foto's. Plus *YouTube-hoofdstukken kopiëren*. Kost ongeveer 10 GB per uur; bij weinig ruimte komt er een waarschuwing. Let op: na een herstart van de app zijn de beelden weg, en een nieuwe wedstrijd wist de vorige.
- **Watch:** de teamnaam op de tegels is smaller gezet, zodat "NAAM / NAAM" past.

### Testen
1. Tandwiel › Teams en spelers: zet vier spelers op hun plek. De Watch toont "NAAM / NAAM".
2. Tik *Partners wisselen* drie keer: je komt terug bij de eerste indeling.
3. Vul een lange naam in (bv. "VAN DER WESTHUIZEN"). Maak een clip met ⭐ en kijk of de naam heel blijft.
4. Zet *Hele wedstrijd filmen* aan, speel 5 minuten, open de wedstrijd en tik *Hele wedstrijd opslaan*.

### Nog niet in deze versie
- **Livestream naar YouTube.** Volgt als volgende stap; daarvoor moet in Xcode het pakket HaishinKit worden toegevoegd.
- Wedstrijdklok in het scorebord, en vaste groepen van vier.
