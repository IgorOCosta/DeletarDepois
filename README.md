# Grafana Panel Profiler

Este projeto sobe um stack com Grafana, Prometheus, Pushgateway, Loki e Grafana Alloy para identificar quais panels/dashboards possuem queries mais custosas.

O objetivo principal é responder perguntas como:

```text
Qual dashboard tem qual panel demorando mais para coletar dados?
```

## Componentes

- **Grafana**: onde ficam os dashboards e panels.
- **Prometheus**: datasource consultado pelos panels e também destino das métricas do profiler.
- **Pushgateway**: recebe as métricas geradas pelo profiler e deixa o Prometheus coletar.
- **Grafana Panel Profiler**: container que executa o script de profiling a cada 10 minutos.
- **Loki**: recebe logs do Grafana e do profiler.
- **Grafana Alloy**: substitui o Promtail e envia logs para o Loki.

## Como o profiler funciona

A cada execução, o profiler:

1. consulta a API do Grafana para listar os dashboards;
2. busca o JSON de cada dashboard;
3. percorre os panels dentro dos dashboards;
4. pega as queries Prometheus dos panels;
5. executa cada query diretamente contra o Prometheus;
6. mede quanto tempo cada query demorou;
7. publica as métricas no Pushgateway;
8. o Prometheus coleta essas métricas do Pushgateway.

Ele não abre os dashboards no navegador e não mede renderização visual. Ele mede o tempo da query/coleta do panel contra o Prometheus.

## Execução automática

O serviço `grafana-panel-profiler` no `docker-compose.yml` executa o profiler automaticamente a cada 10 minutos.

Para subir o stack:

```powershell
docker compose up -d
```

Para ver se o container está rodando:

```powershell
docker compose ps grafana-panel-profiler
```

Para acompanhar os logs:

```powershell
docker logs grafana_panel_profiler --tail 100
```

O intervalo está configurado no compose com:

```yaml
- -IntervalSeconds
- "600"
```

`600` segundos = 10 minutos.

## Coleta manual no Windows

Mesmo com o container automático, você pode executar uma coleta manual quando quiser:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\profile-grafana-panels.ps1 -RangeMinutes 5 -StepSeconds 60 -Top 20
```

Esse comando coleta usando:

- `RangeMinutes 5`: janela de dados dos últimos 5 minutos;
- `StepSeconds 60`: passo de 60 segundos na query range;
- `Top 20`: mostra no terminal os 20 panels mais lentos daquela execução.

## Coleta manual no Linux/macOS

No Linux ou macOS, use PowerShell Core (`pwsh`):

```bash
pwsh -ExecutionPolicy Bypass -File ./tools/profile-grafana-panels.ps1 -RangeMinutes 5 -StepSeconds 60 -Top 20
```

Se estiver rodando fora dos containers, informe as URLs locais:

```bash
pwsh -ExecutionPolicy Bypass -File ./tools/profile-grafana-panels.ps1 \
  -GrafanaUrl http://localhost:3000 \
  -PrometheusUrl http://localhost:9090 \
  -PushgatewayUrl http://localhost:9091 \
  -RangeMinutes 5 \
  -StepSeconds 60 \
  -Top 20
```

## Métricas geradas

O profiler publica estas métricas no Prometheus:

```promql
grafana_panel_query_duration_ms
grafana_panel_query_success
grafana_panel_query_series
```

### Panels mais lentos

```promql
topk(20, grafana_panel_query_duration_ms{status="success"})
```

### Panels com erro

```promql
grafana_panel_query_success == 0
```

### Panels mais lentos incluindo erros

```promql
topk(20, grafana_panel_query_duration_ms)
```

### Filtrar por dashboard

```promql
topk(10, grafana_panel_query_duration_ms{dashboard_title="Nome do Dashboard",status="success"})
```

## Logs e arquivos gerados

O profiler também grava arquivos em `grafana_logs`:

- `grafana_logs/panel-profiler.log`: logs em formato logfmt, coletados pelo Alloy e enviados ao Loki.
- `grafana_logs/panel-profiler.csv`: resultado da última coleta em CSV.

No Loki, os logs do profiler ficam com:

```logql
{job="grafana-panel-profiler"}
```

## Variáveis dos dashboards

Se um dashboard possui variáveis como `cliente`, `cluster`, `environment`, `instance` ou similares, o profiler usa o valor atual/default salvo no JSON do dashboard.

Hoje ele não testa todas as combinações possíveis de variáveis. Então o resultado responde:

```text
Com os valores default das variáveis, quais panels têm queries mais lentas?
```

Ele ainda não responde completamente:

```text
Considerando todos os clientes, clusters e environments, qual combinação deixa o panel mais lento?
```

Para isso seria necessário expandir variáveis selecionadas, com cuidado para não gerar queries demais.

## Importante

Essa medição não é nativa do Grafana. Ela é feita por um script que lê os dashboards pela API do Grafana, executa as queries no Prometheus e publica os tempos como métricas.

Por isso, o valor medido representa principalmente:

```text
tempo de execução da query Prometheus usada pelo panel
```

Ele não representa:

```text
tempo de renderização do panel no navegador
tempo de carregamento visual do dashboard
tempo de JavaScript/frontend do Grafana
```
