# Suite d’integrazione ExGIP, Kinetic e Pulse

La suite avvia gateway ExGIP veri e usa `ExGIP.Kinetic` e `Spectre.Pulse.GIP` dalle rispettive copie locali. I test HTTP e WebSocket ascoltano su porte libere in loopback. Il test Pulse usa le buste del bridge e i pacchetti GIP firmati con un round-trip autenticato in memoria.

## Esegui i test

Servono Elixir 1.19 o successivo e i checkout di `ex_gip_kinetic` e `spectre_pulse` che contengono i bridge. La suite cerca i checkout accanto a `ex_gip`. Cerca anche Pulse in `../../spectre/spectre_pulse`, a partire dalla radice di ExGIP. Per un’altra disposizione usa i cammini assoluti in `EX_GIP_KINETIC_PATH` e `SPECTRE_PULSE_PATH`.

Dalla radice di ExGIP esegui questi comandi.

```sh
cd integration/runtime_bridges
mix deps.get
mix test --warnings-as-errors
mix format --check-formatted
mix credo --strict
```

Puoi eseguire un solo gruppo con `mix test test/pulse_test.exs` oppure `mix test test/kinetic_test.exs`. La suite ha il proprio `mix.lock` e le sue dipendenze restano in questo progetto di test.

## Cosa viene provato

| Percorso | Verifiche |
| --- | --- |
| Discovery, REST e GIP | Card, manifest, schemi, OpenAPI e le modalità MCP leggono la stessa revisione. HTTP e WebSocket consegnano pacchetti firmati. Un aggiornamento a metà discovery provoca un rifiuto della lettura incoerente. |
| Kinetic MCP | Il dizionario parte vuoto e si aggiorna alla pubblicazione. Gli alias e gli slot seguono la revisione. Una richiesta ritirata resta consultabile, una revoca blocca l’effetto e una dichiarazione semantica invalida può essere fermata prima della pubblicazione. |
| Pulse e GIP | Una nuova capability può cambiare l’atto Pulse da `request` a `query`. I retry mantengono lo stesso identificatore e gli esiti firmati conservano contratto, digest e sequenza. Sono verificati anche revoca e scarto dopo errori di autenticazione. |

## Come collegare Pulse al catalogo

Il bridge usa il resolver `:interaction` dell’applicazione per classificare un riferimento come `animals.report@1.0`. Se il resolver legge solo il manifest attivo, una versione ritirata sparisce dalla sua mappa. Il retry viene allora rifiutato da Pulse prima che il gateway possa riconoscere la richiesta già salvata.

Passa al bridge un resolver che interroga il gateway competente per il lato della connessione.

```elixir
interaction = fn reference ->
  ExGIP.interaction_kind(gateway, destination_domain, reference)
end

pulse_options = Keyword.put(pulse_options, :interaction, interaction)
```

Sul ricevente, `destination_domain` è il suo dominio locale e il resolver trova anche i contratti storici. Sul chiamante, è il dominio remoto e la funzione legge i contratti importati localmente. Il resolver sceglie l’atto della busta. L’autorizzazione e l’esito restano responsabilità del gateway.

Quando appare una nuova versione remota, il chiamante aggiorna esplicitamente gli import fidati. Se usa un journal persistente, deve conservare anche i contratti e gli schemi delle versioni richieste dagli handle ancora aperti. Al riavvio può fornire un unico manifest locale per dominio che contenga queste versioni insieme alle nuove.

## Come proteggere il dizionario Kinetic

Una stringa come `REPORT ANIMAL!` è un dato valido per la definizione GIP. Il parser Kinetic la rifiuta come comando, e una capability con questo errore può rendere indisponibile il dizionario per tutto il catalogo. Applica questo controllo al registry dell’applicazione che espone Kinetic.

```elixir
validate_kinetic = fn revision ->
  kinetic? =
    revision.bundle.interfaces
    |> Keyword.get_values(:mcp)
    |> Enum.any?(&(&1[:mode] == :kinetic))

  if kinetic? do
    with {:ok, _entries} <-
           ExGIPKinetic.Registry.import_capabilities(revision.bundle.catalog),
         do: :ok
  else
    :ok
  end
end

registry = Keyword.put(registry, :validate, validate_kinetic)
```

Il controllo si applica al catalogo candidato. Una bozza rifiutata lascia attiva la revisione precedente. Quando una capability viene ritirata, usa `action.command` con `operation: "status"` e il `request_id` originale per leggere l’esito. Per una ripresentazione esatta del contratto storico puoi usare la route REST con l’ID e la versione originali, oppure lasciare avanzare il journal al worker.
