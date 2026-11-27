# Databricks notebook source
# MAGIC %md
# MAGIC # Estadísticas de transacciones por canal
# MAGIC
# MAGIC **Pregunta.** ¿Cómo varían los importes de las transacciones entre los canales Online y Store?
# MAGIC
# MAGIC **Fuente.** Ejemplo sintético de la actividad. Son 200 transacciones generadas con NumPy y semilla 42. Los importes están en unidades sintéticas. Ambos canales se generan con la misma distribución y se introduce intencionalmente un importe faltante. El análisis usa el conjunto completo después de la limpieza.
# MAGIC
# MAGIC **Pipeline.** Generar datos, comprobar su calidad, calcular los estadísticos, elaborar las gráficas y, cuando se habilite, publicar un registro agregado para la alerta de Databricks.

# COMMAND ----------

# MAGIC %md
# MAGIC ## 1. Entorno y parámetros
# MAGIC **Control de versión.** La semilla, la huella de entrada y los conteos se comparan entre la prueba y el Job.
# MAGIC
# MAGIC **Cómo verificar la salida.** En la última celda, compara la mediana y el total de filas analizadas del bloque `MLOPS_RESULT` con la salida del Job.
# MAGIC
# MAGIC La semilla fija la secuencia aleatoria. Las versiones permiten comparar ejecuciones. El Job ejecuta el mismo notebook y puede omitir el render de las gráficas.

# COMMAND ----------

# MAGIC %pip install plotly==7.2.0

# COMMAND ----------

import hashlib
import json

import numpy as np
import pandas as pd
import plotly
import plotly.express as px

SEED = 42
EXPECTED_RAW = 200
EXPECTED_ANALYZED = 199
EXPECTED_MISSING_AMOUNT = 1
EXPECTED_COUNTS = {"Online": 99, "Store": 100}
QUALITY_TABLE = "workspace.mlops_a00839859.stats_quality"

in_databricks = "dbutils" in globals()
execution = "local"
publish_quality = False

if in_databricks:
    dbutils.widgets.dropdown("ejecucion", "interactivo", ["interactivo", "job"])
    dbutils.widgets.dropdown("publicar_control", "no", ["no", "si"])
    execution = dbutils.widgets.get("ejecucion")
    publish_quality = dbutils.widgets.get("publicar_control") == "si"

versions = {"numpy": np.__version__, "pandas": pd.__version__, "plotly": plotly.__version__}
print("Versiones:", json.dumps(versions, sort_keys=True))
print(f"Modo: {execution} | Semilla: {SEED} | Publicar control: {publish_quality}")

# COMMAND ----------

# MAGIC %md
# MAGIC ## 2. Generación y limpieza
# MAGIC Cada fila representa una transacción. Se excluyen filas incompletas o con importes inválidos. El valor original se conserva en `raw` para poder explicar qué se descartó. Una huella del CSV resultante ayuda a confirmar que la entrada coincide entre corridas.

# COMMAND ----------

rng = np.random.default_rng(SEED)
raw = pd.DataFrame({
    "channel": ["Online"] * 100 + ["Store"] * 100,
    "amount": np.round(rng.lognormal(3.5, 0.6, EXPECTED_RAW), 2),
})
raw.loc[0, "amount"] = np.nan

input_csv = raw.to_csv(index=False, float_format="%.2f", lineterminator="\n")
data_sha256 = hashlib.sha256(input_csv.encode("utf-8")).hexdigest()

missing_amount = int(raw["amount"].isna().sum())
missing_channel = int(raw["channel"].isna().sum())
invalid_amount = int((~raw["amount"].isna() & ~np.isfinite(raw["amount"])).sum())
valid_rows = raw["channel"].notna() & np.isfinite(raw["amount"])
clean = raw.loc[valid_rows].copy()

raw_count = len(raw)
analyzed_count = len(clean)
excluded_count = raw_count - analyzed_count
group_counts = {name: int(count) for name, count in clean.groupby("channel").size().items()}

quality_errors = []
if (raw_count, analyzed_count, excluded_count) != (EXPECTED_RAW, EXPECTED_ANALYZED, 1):
    quality_errors.append("Conteos de filas fuera de lo esperado")
if (missing_amount, missing_channel, invalid_amount) != (EXPECTED_MISSING_AMOUNT, 0, 0):
    quality_errors.append("Faltantes o importes inválidos fuera de lo esperado")
if group_counts != EXPECTED_COUNTS or sum(group_counts.values()) != analyzed_count:
    quality_errors.append("Los conteos por canal no reconcilian")
if analyzed_count < 2:
    quality_errors.append("La desviación muestral necesita al menos dos observaciones")

print(f"Originales: {raw_count} | Excluidas: {excluded_count} | Analizadas: {analyzed_count}")
print(f"Importes faltantes: {missing_amount} | Canales faltantes: {missing_channel} | Importes inválidos: {invalid_amount}")
print("Filas por canal:", group_counts)
print("SHA-256 de la entrada:", data_sha256)

# COMMAND ----------

# MAGIC %md
# MAGIC ## 3. Estadísticas descriptivas
# MAGIC La media resume el importe promedio. La mediana es el punto que deja la mitad de las observaciones a cada lado. La desviación estándar muestral mide la dispersión y usa `n - 1`. Q1 y Q3 delimitan la mitad central de los importes.

# COMMAND ----------

amounts = clean["amount"]
stats = {
    "media": float(amounts.mean()),
    "mediana": float(amounts.median()),
    "desviacion_muestral": float(amounts.std(ddof=1)),
    "minimo": float(amounts.min()),
    "q1": float(amounts.quantile(0.25)),
    "q3": float(amounts.quantile(0.75)),
    "maximo": float(amounts.max()),
}
summary_by_channel = clean.groupby("channel")["amount"].agg(["count", "mean", "median", "std"])
print(pd.Series(stats, name="importe").round(2).to_string())
print("\nPor canal:")
print(summary_by_channel.round(2).to_string())

# COMMAND ----------

# MAGIC %md
# MAGIC ## 4. Visualización e interpretación
# MAGIC El histograma muestra cuántas transacciones caen en cada intervalo. El diagrama de caja muestra la mediana, la mitad central y los puntos alejados para cada canal. Ambos usan las mismas filas limpias que las estadísticas.

# COMMAND ----------

histogram = px.histogram(
    clean, x="amount", nbins=20,
    title="Distribución de importes",
    labels={"amount": "Importe (unidades sintéticas)"},
    color_discrete_sequence=["#12695D"], template="plotly_white",
)
histogram.update_layout(yaxis_title="Número de transacciones", bargap=0.05, height=460)

box = px.box(
    clean, x="channel", y="amount", color="channel", points="outliers",
    category_orders={"channel": ["Online", "Store"]},
    title="Importes por canal",
    labels={"channel": "Canal", "amount": "Importe (unidades sintéticas)"},
    color_discrete_map={"Online": "#12695D", "Store": "#AE601E"},
    template="plotly_white",
)
box.update_layout(showlegend=False, height=460)

if execution == "interactivo" and "displayHTML" in globals():
    displayHTML(histogram.to_html(full_html=False, include_plotlyjs=True))

# COMMAND ----------

if execution == "interactivo" and "displayHTML" in globals():
    displayHTML(box.to_html(full_html=False, include_plotlyjs=True))

# COMMAND ----------

# MAGIC %md
# MAGIC ## 5. Interpretación del ejemplo
# MAGIC
# MAGIC - La media de **37.61** supera la mediana de **32.06**. El histograma tiene una cola hacia montos altos, coherente con una media empujada por unos pocos importes grandes.
# MAGIC - En el diagrama de caja, **Store** muestra un extremo alto de **190.25**, aunque su mediana de **30.64** es menor que la de **Online** (**32.78**). La media de Store es más alta y su dispersión muestral es mayor.
# MAGIC - Quedaron 99 filas de Online y 100 de Store porque se introdujo un faltante en Online. En una fuente real habría que investigar por qué faltan datos antes de generalizar.
# MAGIC - La fuente se simuló con la misma distribución para ambos canales. Las diferencias de esta muestra sirven para describirla. Para afirmar un efecto del canal necesitaríamos otro diseño y datos pertinentes.

# COMMAND ----------

# MAGIC %md
# MAGIC ## 6. Evidencia del Job y control de calidad
# MAGIC Si se activa `publicar_control`, el notebook agrega una fila de métricas a una tabla Delta dedicada a la actividad. La alerta SQL lee el resultado más reciente. Un error de calidad se guarda antes de hacer fallar la ejecución. El resumen JSON y la huella de la entrada permiten conciliar una corrida interactiva con el Job.

# COMMAND ----------

quality_ok = not quality_errors
result = {
    "execution": execution,
    "seed": SEED,
    "input_sha256": data_sha256,
    "raw_rows": raw_count,
    "missing_amount": missing_amount,
    "missing_channel": missing_channel,
    "invalid_amount": invalid_amount,
    "excluded_rows": excluded_count,
    "analyzed_rows": analyzed_count,
    "group_rows": sum(group_counts.values()),
    "group_counts": group_counts,
    "quality_ok": quality_ok,
    "statistics": {key: round(value, 4) for key, value in stats.items() if np.isfinite(value)},
    "versions": versions,
}

if publish_quality:
    from pyspark.sql import functions as F

    spark.sql("CREATE SCHEMA IF NOT EXISTS workspace.mlops_a00839859")
    metrics = spark.createDataFrame(
        [(execution, SEED, data_sha256, raw_count, analyzed_count, missing_amount,
          sum(group_counts.values()), quality_ok, "; ".join(quality_errors))],
        "ejecucion string, semilla int, entrada_sha256 string, filas_originales long, "
        "filas_analizadas long, importes_faltantes long, filas_por_canal long, "
        "calidad_ok boolean, motivos string",
    ).withColumn("registrado_en", F.current_timestamp())
    metrics.write.format("delta").mode("append").saveAsTable(QUALITY_TABLE)
    print(f"Control publicado en {QUALITY_TABLE}")

result_json = json.dumps(result, ensure_ascii=False, sort_keys=True)
print(f"MLOPS_RESULT {result_json}")

if quality_errors:
    raise ValueError(" | ".join(quality_errors))
if in_databricks and execution == "job":
    dbutils.notebook.exit(result_json)
