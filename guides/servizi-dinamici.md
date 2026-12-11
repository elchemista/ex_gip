# Cambiare un servizio mentre è in esecuzione

Su Animalia c’è un modulo per segnalare animali in difficoltà. Oggi chiede il luogo. Domani deve chiedere anche se serve un intervento urgente. Una persona potrebbe aver già compilato il vecchio modulo e aspettare l’approvazione.

ExGIP conserva le due versioni. Le nuove segnalazioni usano il nuovo modulo. La segnalazione in attesa può finire con il contratto con cui è iniziata. Il gateway continua a funzionare durante il cambio.

## Prova Animalia sul tuo computer

Dalla radice di ExGIP esegui questi due comandi.

```sh
mix deps.get
mix run examples/runtime_service.exs
```

Lo script apre un server HTTP locale su una porta libera. Legge la Service Card, invia `report-42`, pubblica una revisione e ricontrolla Card e OpenAPI. Poi approva la segnalazione già presente e invia `report-43` con il nuovo campo `urgent`. Verifica anche che il processo del gateway sia lo stesso prima e dopo la pubblicazione.

1. La revisione **1** offre `animals.report@1.0`. `report-42` resta in `awaiting_approval`.
2. L’operatore apre una bozza. Mentre la modifica, la Card mostra ancora la revisione **1**.
3. L’operatore pubblica la revisione **2**. Card e OpenAPI offrono `animals.report@2.0`.
4. Animalia approva `report-42`. Il risultato indica che ha eseguito `animals.report@1.0`. La richiesta `report-43` usa `2.0`.

Ogni risposta dinamica di discovery indica la revisione con l’header `x-gip-service-revision`. Puoi usare lo stesso valore per capire da quale pubblicazione arrivano due risposte. Lo schema della Service Card resta compatibile con i client esistenti.

`ExGIP.Service.Discovery.fetch/2` controlla la revisione della Card, del manifest e degli schemi. Se la pubblicazione cambia durante la lettura, restituisce `{:error, :service_revision_changed}`. Il chiamante può allora ripartire dalla Card e importare il nuovo insieme di documenti.

## La definizione descrive il servizio

Un modulo scritto con la DSL restituisce la sua definizione iniziale con `Animalia.Service.definition()`. In un’applicazione puoi salvare la stessa struttura come JSON con `Definition.encode/1` e rileggerla con `Definition.decode/1`.

Puoi anche costruirla in Elixir. L’esempio seguente dichiara un’operazione pubblica e il nome di un handler che l’applicazione registra all’avvio.

```elixir
alias ExGIP.Service.{Capability, Definition}

report =
  Capability.new(
    id: "animals.report",
    version: "1.0",
    description: "Report an animal in need",
    status: :active,
    visibility: :public,
    input_schema: %{
      "type" => "object",
      "properties" => %{"location" => %{"type" => "string"}},
      "required" => ["location"]
    },
    output_schema: %{"type" => "object"},
    governance: %{
      "purposes" => ["animal_welfare"],
      "relation" => "community_member",
      "effects" => ["report_created"],
      "approval" => "required"
    },
    binding: %{"type" => "local", "handler" => "record_report"}
  )

service =
  Definition.new(identity: "https://animalia.example", name: "Animalia")
  |> Definition.add_capability(report)
  |> Definition.expose(:rest)
  |> Definition.expose(:mcp, mode: :standard)

{:ok, json} = Definition.encode(service)
{:ok, service} = Definition.decode(json)
```

Una piattaforma può condividere un gruppo di capabilities con un’altra. `Definition.include/2` accetta una lista, un’altra definizione oppure un modulo locale con `definition/0`. L’inclusione verifica che gli identificatori di ogni versione siano distinti. La validazione completa avviene prima della pubblicazione.

## Avvia il registro accanto al gateway

Aggiungi il nodo all’albero di supervisione. `ExGIP.Node` avvia il registro e poi il gateway. In questo esempio `Animalia.AdminAuthorization` è una policy dell’applicazione che implementa `ExGIP.Service.Administration`. La policy riceve il contesto amministrativo autenticato, l’azione, la definizione e le opzioni e restituisce `{:ok, actor_id}` quando la permette.

```elixir
children = [
  {ExGIP.Node,
   {service,
    name: Animalia.Gateway,
    secret: signing_seed,
    adapter: Animalia.Governance,
    handlers: %{"record_report" => &Animalia.Reports.record/3},
    registry: [
      name: Animalia.Registry,
      authorization: {Animalia.AdminAuthorization, []},
      store: {ExGIP.Service.Store.File, directory: "/var/lib/animalia/services"}
    ]}}
]
```

Se usi la DSL, passa `Animalia.Service` al posto di `service`. Gli handler dichiarati dalla DSL sono disponibili con il nome `id@versione`. L’esempio eseguibile riusa l’handler `animals.report@1.0` per la seconda versione e il codice dell’handler riceve la richiesta con il riferimento effettivo `animals.report@2.0`.

In Phoenix puoi montare CardPlug al livello della radice e usare ServicePlug sotto un prefisso. Usa le stesse opzioni di esposizione nei due punti.

```elixir
# In AnimaliaWeb.Endpoint, prima di plug AnimaliaWeb.Router.
plug ExGIP.Service.CardPlug,
  registry: Animalia.Registry,
  mount: "/services",
  service_options: [registry: Animalia.Registry, authorization: Animalia.Authorization]

# In AnimaliaWeb.Router.
forward "/services", ExGIP.ServicePlug,
  registry: Animalia.Registry,
  authorization: Animalia.Authorization
```

Il server REST usa il percorso generico `/services/api/capabilities/{id}/{version}`. Una pubblicazione aggiorna Card, manifest, schemi pubblici, OpenAPI, MCP standard e ingressi GIP HTTP e WebSocket per i protocolli abilitati. Per MCP Kinetic dichiara `Definition.expose(service, :mcp, mode: :kinetic)` e passa `mcp_adapters: [kinetic: ExGIP.Kinetic]` a ServicePlug e dentro `:service_options` di CardPlug. Puoi riusare l’adapter dichiarato nella DSL passando `service: Animalia.Service` nelle stesse opzioni. La libreria dell’adapter si installa nell’applicazione che lo usa. Il bridge riceve il catalogo della revisione letta all’ingresso della richiesta MCP.

## Modifica una bozza e pubblicala

L’applicazione può collegare questi comandi a un pannello amministrativo o a un workflow di approvazione. Passa a ogni chiamata il contesto ricavato dall’autenticazione, come l’identità dell’operatore e le autorizzazioni verificate dall’applicazione.

```elixir
alias ExGIP.Service.Registry

{:ok, draft, base} = Registry.open_draft(Animalia.Registry, admin_context)

:ok =
  Registry.update_capability(
    Animalia.Registry,
    draft,
    "animals.report@1.0",
    [description: "Report an animal that needs help"],
    admin_context
  )

{:ok, revision} =
  Registry.publish(Animalia.Registry, draft, admin_context, expected_revision: base)

revision.number
```

Due operatori possono partire dalla stessa revisione. Quando uno pubblica, l’altro riceve `{:error, {:revision_conflict, numero_attivo}}`. Può aprire una nuova bozza e ripetere la modifica dopo aver letto la configurazione aggiornata.

Usa `ExGIP.Service.Registry.add_capability/4`, `enable_capability/4`, `retire_capability/4` e `disable_capability/4` per cambiare le operazioni. `ExGIP.Service.Registry.include_capabilities/4` aggiunge un intero pacchetto di capabilities alla bozza dopo aver controllato tutte le collisioni. `ExGIP.Service.Registry.set_interfaces/4` accetta la lista JSON delle interfacce da esporre. `ExGIP.Service.Registry.replace_definition/4` importa nella bozza una definizione completa preparata altrove. `ExGIP.Service.Registry.get/1` restituisce la definizione attiva e `ExGIP.Service.Registry.revision/2` recupera una pubblicazione precedente con il suo audit.

## Scegli come trattare le richieste in corso

| Cambio | Cosa succede |
| --- | --- |
| Correggi una descrizione o aggiungi un alias | Pubblica una nuova revisione dello stesso servizio. Puoi riusare il numero di versione della capability. |
| Cambi lo schema, l’effetto, il binding o i requisiti di governance | Aggiungi una versione della capability e pubblica la nuova revisione. |
| Ritiri `animals.report@1.0` | Il gateway accetta solo la prosecuzione delle richieste già registrate. Chi l’ha già usata può ancora leggere lo stato e arrivare all’esito con il suo contratto. |
| Disabiliti `animals.report@1.0` | La prossima verifica di governance blocca gli effetti in attesa e registra `capability_revoked`. Gli esiti già registrati restano consultabili secondo le autorizzazioni correnti. |
| Ripristini una configurazione precedente | `ExGIP.Service.Registry.rollback/4` pubblica un nuovo numero di revisione conservando la cronologia e le revoche correnti. |

Per revocare o riattivare una versione usa le azioni amministrative esplicite. Una modifica alla definizione JSON conserva le revoche correnti fino a una pubblicazione che include un’azione autorizzata di riattivazione.

Se una richiesta REST o MCP si interrompe durante la pubblicazione, consulta lo stato con lo stesso `request_id`. Se il gateway ha rifiutato la nuova presentazione per `revision_conflict`, rileggi discovery prima di ripresentarla.

## Collega gli handler e conserva lo storico

Il **binding** è il nome che collega la descrizione di una capability al lavoro da fare. Quando il registro pubblica, il nodo verifica che il nome esista fra quelli registrati dall’applicazione. Le definizioni JSON contengono i dati e i nomi dei binding.

Con `binding_adapters: %{"gip" => Animalia.VeterinaryHandoff}` puoi registrare un tipo di binding per richieste a un servizio GIP fidato. `Animalia.VeterinaryHandoff` implementa `ExGIP.Service.Binding`, verifica il nome della connessione e prepara un’istruzione nelle risorse locali. Un worker dell’applicazione esegue la consegna dopo il commit con lo stesso identificatore a ogni tentativo, usando il proprio client GIP e le policy di consegna. Per un’API HTTP, un agente o una composizione usa lo stesso confine e autorizza separatamente gli effetti. Il gateway chiama l’handler nella transazione che salva l’esito e il lavoro preparato.

Il registro in memoria usa ETS. Il `File` store conserva revisioni e audit in JSON e supporta un nodo BEAM scrittore. In produzione, metti la directory su un volume persistente. Puoi implementare `ExGIP.Service.Store` su un database con aggiornamento condizionale della revisione. Conserva separatamente anche il journal di ExGIP se vuoi riprendere le richieste dopo il riavvio, per esempio con l’opzione `database:` per SQLite. Le bozze aperte sono temporanee. Al riavvio il nodo ricarica le pubblicazioni con i relativi contratti e registra nuovamente gli handler fidati dalla configurazione dell’applicazione.

Se attivi il registro in un nodo esistente, parti dalla definizione che il gateway ha usato per le richieste già nel journal. Pubblica le nuove versioni dopo l’avvio del registro, quando ExGIP può registrare la revisione delle nuove richieste.

## Prova i bridge Kinetic e Pulse

La suite facoltativa in `integration/runtime_bridges` usa i bridge reali e verifica che la nuova revisione arrivi a discovery, REST e MCP. Prova anche i retry Pulse con versioni ritirate, gli esiti firmati e la revoca dopo l’ammissione. Il README della suite spiega come collegare il resolver storico di Pulse e come validare il dizionario Kinetic prima di pubblicare.
