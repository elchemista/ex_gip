# Da una segnalazione Animalia a un servizio GIP

Immagina che Alice trovi un cane ferito a Como. Vuole inviare descrizione e
luogo ad Animalia. Animalia riconosce Alice, mette la segnalazione in attesa
e la registra dopo l'approvazione di un operatore. Più tardi Alice può
chiedere a che punto è, anche se ha chiuso il client con cui l'ha inviata.

In GIP, `animals.report@1.0` è una **capability**. Il nome dice quale
azione chiedi. La versione dice quali campi invii e quale risposta puoi
aspettarti. L'**handler** è la funzione Elixir che registra la segnalazione.

## 1. Lancia il primo esempio

Apri il repository `ex_gip` sul branch che contiene la guida. Ti servono
Elixir 1.18 o successivo e una versione di Erlang compatibile con Elixir.

```sh
mix deps.get
mix run examples/governed_service.exs
```

Il demo avvia Animalia e un secondo gateway sul tuo computer. Usa dati
fittizi e una porta locale scelta automaticamente. Il programma fa le
stesse richieste HTTP di un client, controlla ogni risposta e si chiude.

Segui questi passaggi nell'output.

1. **Scopri il servizio.** La Service Card elenca `animals.report` e le
   interfacce che puoi usare. Il manifest collegato descrive la versione,
   i contratti e le condizioni applicate da Animalia.
2. **Invia la segnalazione.** Alice si autentica e invia `report-42` via
   REST. Il codice HTTP `202` e lo stato `awaiting_approval` dicono che
   Animalia ha preso in carico la richiesta e aspetta una decisione.
3. **Approva e rileggi l'esito.** L'operatore approva. Lo stesso ID ora
   restituisce `completed`, anche passando da REST a MCP. La segnalazione
   è stata registrata una volta.
4. **Prova un altro ingresso.** Il secondo gateway consegna una richiesta
   GIP firmata via HTTP e verifica l'esito via WebSocket. Anche questa
   richiesta passa per la politica di Animalia.

[Sorgente del demo Animalia](../examples/governed_service.exs)

## 2. Ripeti i passaggi con `curl`

Nel primo terminale avvia il server del demo. Lascialo aperto.

```sh
mix run examples/governed_service.exs --serve
```

Nel secondo terminale imposta `BASE` al valore stampato. Qui `4000` è un
esempio, usa il numero indicato dal tuo server.

```sh
BASE=http://127.0.0.1:4000
curl -sS "$BASE/.well-known/gip-service.json"
```

La Card è pubblica. Chiunque può capire che Animalia accetta segnalazioni e
leggere gli indirizzi in `interfaces`. L'autorizzazione si controlla quando
Alice usa una capability.

```sh
curl -isS "$BASE/services/api/capabilities/animals.report/1.0" \
  -H 'Authorization: Bearer alice-demo' \
  -H 'Content-Type: application/json' \
  --data '{"request_id":"report-42","input":{"description":"Injured dog","location":"Como"}}'
```

Ti aspetti `202` e `awaiting_approval`. L'ID `report-42` è il numero con cui
ritrovi quella richiesta. Il token `alice-demo` funziona nel demo locale.

Scrivi `report-42` nel terminale del server e premi Invio. Il worker esamina
l'approvazione e avanza la richiesta. Leggi l'esito nel secondo terminale.

```sh
curl -sS "$BASE/services/api/requests/report-42" \
  -H 'Authorization: Bearer alice-demo'
```

Aspetta `completed` e `"report_count":1`. Se hai letto ancora
`awaiting_approval`, ripeti la `GET` dopo un istante. Per leggere lo stesso
esito con MCP standard, chiedi al tool `gip.request.status`.

```sh
curl -sS "$BASE/services/mcp" \
  -H 'Authorization: Bearer alice-demo' \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'MCP-Protocol-Version: 2025-11-25' \
  --data '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"gip.request.status","arguments":{"request_id":"report-42"}}}'
```

Cerca `completed` in `result.structuredContent`. Il `1` esterno serve a
ricollegare la risposta alla chiamata MCP. `report-42` identifica la
segnalazione nel journal di Animalia. Quando hai finito, scrivi `quit` nel
terminale del server.

Se hai `uv`, puoi fare gli stessi passaggi in automatico con l'SDK Python
di MCP. Lo script avvia il server, scopre i tool, invia la segnalazione,
conferma l'approvazione nel terminale del demo e controlla `completed`.

```sh
uv run examples/governed_service_client.py
```

## 3. Capisci chi fa cosa

| Pezzo | Domanda a cui risponde | Nell'esempio |
| --- | --- | --- |
| Service Card | Quali azioni offre il servizio e dove lo contatto? | Alice trova `animals.report` e gli indirizzi di Animalia. |
| Manifest e schemi | Quali dati devo dare e quali dati posso ricevere? | `description` e `location` fanno parte del contratto. |
| Autenticazione | Chi mi sta chiedendo l'azione? | Il token del demo identifica Alice. Un gateway nativo usa la chiave pubblica configurata per il mittente. |
| Governance | Questa richiesta può essere eseguita ora? | La politica di Animalia richiede la relazione prevista e l'approvazione dell'operatore. |
| Handler | Che lavoro viene fatto dopo l'ammissione? | Animalia registra la segnalazione. |
| Journal | Come ritrovo la richiesta e il suo esito? | Cerco `report-42` per lo stesso soggetto. |

L'applicazione scrive l'handler una volta perché ogni ingresso consegna al
gateway la stessa richiesta. REST la riceve come JSON. MCP standard la
riceve come argomenti di un tool. Kinetic parte da una frase, trova l'azione
e converte i campi nel JSON del contratto. Una segnalazione con `location`
mancante non può arrivare all'handler da nessuno di questi ingressi.

Quando perdi la risposta, chiedi prima lo stato con lo stesso ID. Se
ritrasmetti, usa anche la stessa versione e gli stessi dati. Animalia
ritrova l'interazione esistente. Se cambi i dati mantenendo l'ID, REST
risponde `409`. Per una nuova segnalazione usa un nuovo ID.

## 4. Cambia il modo di parlare con il servizio

| Esempio | Cosa vedrai | Come si lancia |
| --- | --- | --- |
| GIP HTTP e WebSocket | Invia un pacchetto firmato via HTTP, leggi gli esiti firmati via WebSocket. | In `ex_gip`, `mix run examples/http_websocket.exs` |
| MCP Kinetic | Leggi il vocabolario, cerca la capability e invia un comando con campi tipizzati. | In `ex_gip_kinetic`, `mix run examples/kinetic_mcp.exs` |
| A2A | Un host HTTP riceve `SendMessage`, controlla il mittente e passa i byte firmati al gateway. | In `ex_gip`, `mix run examples/a2a.exs` |
| Pulse | Il demo perde una risposta di consegna, poi recupera l'esito firmato con lo stesso ID. | In `spectre_pulse/examples/gip`, `mix run demo.exs` |
| Spectre | Un agente prepara la richiesta, GAM chiede conferma e un'attività legge l'esito firmato. | In `spectre_gip`, `mix run examples/first_request.exs`. Aggiungi `--reject` per provare il rifiuto. |

Ogni progetto Mix ha le proprie dipendenze. Esegui `mix deps.get` dal
progetto dell'esempio. Le librerie di integrazione usano un checkout di
ExGIP con questa funzionalità. Il README di ogni progetto indica il
percorso atteso e la variabile da impostare se le cartelle sono diverse.

[Come montare le interfacce in Phoenix](governed-service-interface.md) · [Esempi nativi, gRPC, A2A e MCP](integrations.md)

## 5. Controlla il lavoro

Dalla radice di `ex_gip` esegui questi comandi.

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test --warnings-as-errors --cover
mix credo --strict
mix dialyzer
mix docs --warnings-as-errors
```

I test eseguono casi concreti come una richiesta accettata, un permesso
negato e un ID riutilizzato con dati diversi. Credo controlla la
leggibilità del codice. Dialyzer controlla i tipi che il programma può
produrre e usare. La prima esecuzione di Dialyzer prepara una cache delle
dipendenze e può richiedere qualche minuto. ExDoc controlla che la
documentazione si possa generare.

Nel repository `gip`, `make check` verifica gli esempi JSON, le firme dei
vettori e il modello Lean. Con i due repository uno accanto all'altro,
`make reference` controlla la corrispondenza dei file del protocollo con
quelli distribuiti da ExGIP ed esegue i demo principali.
