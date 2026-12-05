-- Ejecutar después de FEMSA_Auditoria_Piloto.ipynb en su misma sesión Spark.
-- Agregar celdas SQL secuenciales (%sql) y ejecutar una sentencia por celda.
-- También se puede llamar spark.sql(sentencia) en orden desde una celda Python.
-- El SQL Editor independiente y las celdas paralelas no comparten estas vistas.
-- Solo se crean vistas temporales. Las fechas iniciales corresponden a modo DEMO.
-- Para el corte académico usar 2026-01-01, 2026-09-01 y 2026-10-01.
-- IQR por sociedad, moneda y par requiere 30 asientos de base y Q3 > Q1.
-- Cola ECDF por los mismos segmentos requiere 100 históricos y usa <= 1%.
-- Ausencia observada exige 30 asientos del cargo y rareza positiva exige 100.
-- Los límites del piloto sirven para priorizar revisión humana de candidatos.

CREATE OR REPLACE TEMP VIEW femsa_grafo_parametros AS
SELECT inicio_historico, inicio_revision, fin_revision, soporte_minimo
FROM VALUES (DATE '2026-10-01', DATE '2026-11-01', DATE '2026-12-01', 30)
     AS p(inicio_historico, inicio_revision, fin_revision, soporte_minimo)
WHERE ASSERT_TRUE(inicio_historico < inicio_revision AND inicio_revision < fin_revision
                  AND soporte_minimo >= 30, 'Revisar ventanas y soporte del piloto') IS NULL;

-- Grano del grafo bipartito: un asiento, una cuenta y un lado.
-- El importe pertenece a las líneas de ese nodo en el asiento.
CREATE OR REPLACE TEMP VIEW femsa_grafo_asiento_cuenta AS
SELECT l.asiento_id, a.sociedad, a.fecha_contable, a.moneda, l.cuenta, l.familia, l.lado,
       COUNT(*) AS lineas_en_vinculo, SUM(ABS(l.importe)) AS importe_bruto_del_vinculo
FROM femsa_oro_lineas l
JOIN femsa_plata_asientos a USING (asiento_id)
WHERE a.problema_datos IS NULL AND l.cuenta IS NOT NULL AND l.importe <> 0
GROUP BY l.asiento_id, a.sociedad, a.fecha_contable, a.moneda, l.cuenta, l.familia, l.lado;

-- El importe total de un asiento balanceado se mide solo por sus cargos.
CREATE OR REPLACE TEMP VIEW femsa_grafo_universo AS
SELECT a.asiento_id, a.sociedad, a.fecha_contable, a.moneda, a.problema_datos,
       a.lineas_en_asiento, a.lineas_sin_familia,
       CASE WHEN a.problema_datos IS NULL
            THEN SUM(CASE WHEN l.lado = 'S' THEN l.importe ELSE 0 END) END AS importe_asiento
FROM femsa_plata_asientos a
JOIN femsa_oro_lineas l USING (asiento_id)
GROUP BY a.asiento_id, a.sociedad, a.fecha_contable, a.moneda, a.problema_datos,
         a.lineas_en_asiento, a.lineas_sin_familia;

-- Dirección contable de cargo y abono. Un vínculo significa coaparición.
-- Las cuentas se agrupan antes de unir lados para evitar productos entre líneas.
-- Los pares se cuentan por asiento. El importe completo es contexto repetible,
-- nunca valor asignado al par ni un total que pueda sumarse entre pares.
CREATE OR REPLACE TEMP VIEW femsa_grafo_pares_por_asiento AS
WITH lados AS (
  SELECT asiento_id, familia, lado, COUNT(*) AS cuentas, MIN(cuenta) AS primera_cuenta
  FROM femsa_grafo_asiento_cuenta
  WHERE familia IS NOT NULL
  GROUP BY asiento_id, familia, lado
), reglas_en_par AS (
  SELECT m.asiento_id,
         CASE WHEN l.lado = 'S' THEN m.familia_a ELSE m.familia_b END AS familia_cargo,
         CASE WHEN l.lado = 'S' THEN m.familia_b ELSE m.familia_a END AS familia_abono,
         ARRAY_SORT(COLLECT_SET(m.regla_id)) AS reglas
  FROM femsa_oro_motivos m
  JOIN femsa_oro_lineas l ON l.asiento_id = m.asiento_id AND l.linea = m.linea_a
  GROUP BY m.asiento_id,
           CASE WHEN l.lado = 'S' THEN m.familia_a ELSE m.familia_b END,
           CASE WHEN l.lado = 'S' THEN m.familia_b ELSE m.familia_a END
)
SELECT u.asiento_id, u.sociedad, u.fecha_contable, u.moneda,
       s.familia AS familia_cargo, h.familia AS familia_abono,
       u.importe_asiento, u.lineas_en_asiento > 2 AS asiento_multilinea,
       u.lineas_sin_familia > 0 AS mapeo_parcial,
       COALESCE(r.reglas, CAST(ARRAY() AS ARRAY<STRING>)) AS reglas
FROM lados s
JOIN lados h ON h.asiento_id = s.asiento_id AND s.lado = 'S' AND h.lado = 'H'
            AND (s.cuentas > 1 OR h.cuentas > 1 OR s.primera_cuenta <> h.primera_cuenta)
JOIN femsa_grafo_universo u ON u.asiento_id = s.asiento_id
LEFT JOIN reglas_en_par r ON r.asiento_id = u.asiento_id
                         AND r.familia_cargo = s.familia AND r.familia_abono = h.familia;

-- Cuartiles exactos sobre asientos previos en la misma sociedad, moneda y par.
-- Se compara estrictamente contra Q3 + 1.5 o 3 veces el rango intercuartílico.
-- Los empates en el umbral, la base escasa y el IQR cero no generan alertas.
CREATE OR REPLACE TEMP VIEW femsa_grafo_iqr_detalle AS
WITH estadistica AS (
  SELECT g.sociedad, g.moneda, g.familia_cargo, g.familia_abono,
         COUNT(*) AS soporte_historico,
         PERCENTILE(g.importe_asiento, ARRAY(CAST(0.25 AS DOUBLE), CAST(0.75 AS DOUBLE))) AS cuartiles
  FROM femsa_grafo_pares_por_asiento g CROSS JOIN femsa_grafo_parametros p
  WHERE g.fecha_contable >= p.inicio_historico AND g.fecha_contable < p.inicio_revision
  GROUP BY g.sociedad, g.moneda, g.familia_cargo, g.familia_abono
), comparacion AS (
  SELECT g.*, COALESCE(e.soporte_historico, 0) AS soporte_historico, p.soporte_minimo,
         e.cuartiles[0] AS q1, e.cuartiles[1] AS q3,
         e.cuartiles[1] - e.cuartiles[0] AS iqr
  FROM femsa_grafo_pares_por_asiento g CROSS JOIN femsa_grafo_parametros p
  LEFT JOIN estadistica e ON e.sociedad = g.sociedad AND e.moneda = g.moneda
                         AND e.familia_cargo = g.familia_cargo AND e.familia_abono = g.familia_abono
  WHERE g.fecha_contable >= p.inicio_revision AND g.fecha_contable < p.fin_revision
), umbrales AS (
  SELECT *,
         CASE WHEN soporte_historico >= soporte_minimo AND iqr > 0 THEN q3 + 1.5 * iqr END AS limite_iqr_15,
         CASE WHEN soporte_historico >= soporte_minimo AND iqr > 0 THEN q3 + 3.0 * iqr END AS limite_iqr_30
  FROM comparacion
)
SELECT *, CASE WHEN soporte_historico < soporte_minimo THEN 'BASE_INSUFICIENTE'
               WHEN NOT (iqr > 0) OR iqr IS NULL THEN 'IQR_SIN_VARIACION'
               WHEN importe_asiento > limite_iqr_30 THEN 'SUPERA_3_IQR'
               WHEN importe_asiento > limite_iqr_15 THEN 'SUPERA_1_5_IQR'
               ELSE 'DENTRO_DEL_UMBRAL' END AS estado_iqr
FROM umbrales;

-- Cola superior empírica univariada inspirada en Li et al., IEEE TKDE 2023.
-- Para x, la cola es (1 + históricos con importe >= x) / (1 + tamaño histórico).
-- Los empates se incluyen y las observaciones en revisión no alimentan la base.
-- Esta adaptación usa n >= 100 y marca cola <= 1%. No ejecuta el ECOD multivariado.
-- DOI 10.1109/TKDE.2022.3159580
-- Un histograma por importe distinto se ordena una vez por grupo. La ventana
-- descendente calcula la cola sin cruzar cada caso de revisión con cada histórico.
CREATE OR REPLACE TEMP VIEW femsa_grafo_ecdf_detalle AS
WITH puntos AS (
  SELECT g.sociedad, g.moneda, g.familia_cargo, g.familia_abono, g.importe_asiento,
         COUNT_IF(g.fecha_contable < p.inicio_revision) AS frecuencia_historica,
         COUNT_IF(g.fecha_contable >= p.inicio_revision) AS frecuencia_revision
  FROM femsa_grafo_pares_por_asiento g CROSS JOIN femsa_grafo_parametros p
  WHERE g.fecha_contable >= p.inicio_historico AND g.fecha_contable < p.fin_revision
  GROUP BY g.sociedad, g.moneda, g.familia_cargo, g.familia_abono, g.importe_asiento
), colas AS (
  SELECT *,
         SUM(frecuencia_historica) OVER (
           PARTITION BY sociedad, moneda, familia_cargo, familia_abono
         ) AS n_base_ecdf,
         SUM(frecuencia_historica) OVER (
           PARTITION BY sociedad, moneda, familia_cargo, familia_abono
           ORDER BY importe_asiento DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
         ) AS n_mayor_igual
  FROM puntos
)
SELECT i.*, c.n_base_ecdf,
       CASE WHEN c.n_base_ecdf >= 100 THEN c.n_mayor_igual END AS historicos_mayor_igual_ecdf,
       CASE WHEN c.n_base_ecdf >= 100 THEN TRY_DIVIDE(1 + c.n_mayor_igual, 1 + c.n_base_ecdf) END AS cola_superior_ecdf,
       CASE WHEN c.n_base_ecdf < 100 THEN 'BASE_INSUFICIENTE_ECDF'
            WHEN (1 + c.n_mayor_igual) * 100 <= 1 + c.n_base_ecdf THEN 'SUPERA_COLA_ECDF'
            ELSE 'DENTRO_COLA_ECDF' END AS estado_ecdf
FROM femsa_grafo_iqr_detalle i
JOIN colas c ON c.sociedad = i.sociedad AND c.moneda = i.moneda
            AND c.familia_cargo = i.familia_cargo AND c.familia_abono = i.familia_abono
            AND c.importe_asiento = i.importe_asiento AND c.frecuencia_revision > 0;

-- El denominador cuenta asientos distintos de la misma sociedad, moneda y
-- familia de cargo con al menos un par mapeado. Un asiento puede aportar a varios
-- abonos y cuenta una sola vez en el denominador de su cargo.
-- La ausencia observada exige n >= 30. Una proporción positiva <= 1% exige n >= 100.
CREATE OR REPLACE TEMP VIEW femsa_grafo_recurrencia AS
WITH base_con_cargo AS (
  SELECT g.sociedad, g.moneda, g.familia_cargo,
         COUNT(DISTINCT g.asiento_id) AS asientos_con_cargo_base
  FROM femsa_grafo_pares_por_asiento g CROSS JOIN femsa_grafo_parametros p
  WHERE g.fecha_contable >= p.inicio_historico AND g.fecha_contable < p.inicio_revision
  GROUP BY g.sociedad, g.moneda, g.familia_cargo
), revision_con_cargo AS (
  SELECT sociedad, moneda, familia_cargo, COUNT(DISTINCT asiento_id) AS asientos_con_cargo_revision
  FROM femsa_grafo_iqr_detalle
  GROUP BY sociedad, moneda, familia_cargo
), pares AS (
  SELECT sociedad, moneda, familia_cargo, familia_abono, MAX(soporte_historico) AS asientos_par_base,
         COUNT(DISTINCT asiento_id) AS asientos_par_revision,
         COUNT(DISTINCT CASE WHEN asiento_multilinea THEN asiento_id END) AS asientos_multilinea,
         COUNT(DISTINCT CASE WHEN mapeo_parcial THEN asiento_id END) AS asientos_mapeo_parcial,
         COUNT(DISTINCT CASE WHEN estado_iqr IN ('SUPERA_1_5_IQR','SUPERA_3_IQR') THEN asiento_id END) AS asientos_iqr_15,
         COUNT(DISTINCT CASE WHEN estado_iqr = 'SUPERA_3_IQR' THEN asiento_id END) AS asientos_iqr_30,
         COUNT(DISTINCT CASE WHEN n_base_ecdf >= 100 THEN asiento_id END) AS asientos_ecdf_evaluables,
         COUNT(DISTINCT CASE WHEN estado_ecdf = 'SUPERA_COLA_ECDF' THEN asiento_id END) AS asientos_ecdf_01
  FROM femsa_grafo_ecdf_detalle
  GROUP BY sociedad, moneda, familia_cargo, familia_abono
)
SELECT a.*, COALESCE(b.asientos_con_cargo_base, 0) AS asientos_con_cargo_base,
       v.asientos_con_cargo_revision,
       TRY_DIVIDE(a.asientos_par_base, b.asientos_con_cargo_base) AS tasa_base,
       TRY_DIVIDE(a.asientos_par_revision, v.asientos_con_cargo_revision) AS tasa_revision,
       CASE WHEN COALESCE(b.asientos_con_cargo_base, 0) < 30 THEN 'BASE_INSUFICIENTE'
            WHEN a.asientos_par_base = 0 THEN 'SIN_OCURRENCIAS_OBSERVADAS_EN_BASE'
            WHEN b.asientos_con_cargo_base >= 100
                 AND a.asientos_par_base * 100 <= b.asientos_con_cargo_base THEN 'POCO_FRECUENTE_EN_BASE'
            ELSE 'OBSERVADO_EN_BASE' END AS estado_recurrencia
FROM pares a
JOIN revision_con_cargo v USING (sociedad, moneda, familia_cargo)
LEFT JOIN base_con_cargo b USING (sociedad, moneda, familia_cargo);

-- Revisión rápida. Conteos siempre al grano de asiento cuando el título dice asientos.
-- El inventario sin fecha no entra en la ventana y se reporta como cobertura aparte.
WITH evaluables AS (
  SELECT asiento_id,
         COUNT_IF(estado_iqr NOT IN ('BASE_INSUFICIENTE', 'IQR_SIN_VARIACION')) > 0 AS iqr_evaluable,
         COUNT_IF(n_base_ecdf >= 100) > 0 AS ecdf_evaluable,
         COUNT_IF(estado_ecdf = 'SUPERA_COLA_ECDF') > 0 AS alerta_ecdf
  FROM femsa_grafo_ecdf_detalle
  GROUP BY asiento_id
)
SELECT COUNT(DISTINCT CASE WHEN u.fecha_contable >= p.inicio_revision AND u.fecha_contable < p.fin_revision
                           THEN u.asiento_id END) AS asientos_revision,
       COUNT(DISTINCT CASE WHEN u.fecha_contable >= p.inicio_revision AND u.fecha_contable < p.fin_revision
                                AND u.problema_datos IS NULL THEN u.asiento_id END) AS asientos_revision_con_calidad,
       COUNT(DISTINCT e.asiento_id) AS asientos_revision_con_par,
       COUNT(DISTINCT CASE WHEN e.iqr_evaluable THEN e.asiento_id END) AS asientos_revision_iqr_evaluable,
       COUNT(DISTINCT CASE WHEN u.fecha_contable IS NULL THEN u.asiento_id END) AS asientos_sin_fecha_en_insumo,
       COUNT(DISTINCT CASE WHEN e.ecdf_evaluable THEN e.asiento_id END) AS asientos_revision_ecdf_evaluable,
       COUNT(DISTINCT CASE WHEN e.alerta_ecdf THEN e.asiento_id END) AS asientos_revision_alerta_ecdf
FROM femsa_grafo_universo u CROSS JOIN femsa_grafo_parametros p
LEFT JOIN evaluables e ON e.asiento_id = u.asiento_id;

-- Vínculos de familias ordenados por número de asientos, para construir la vista.
SELECT * FROM femsa_grafo_recurrencia
ORDER BY asientos_par_revision DESC, sociedad, moneda, familia_cargo, familia_abono LIMIT 100;

-- Acción: abrir un asiento sugerido y cruzar sus vínculos con femsa_oro_lineas.
SELECT asiento_id, sociedad, moneda, familia_cargo, familia_abono, estado_iqr, estado_ecdf,
       importe_asiento, limite_iqr_15, limite_iqr_30, soporte_historico,
       historicos_mayor_igual_ecdf, cola_superior_ecdf, reglas, asiento_multilinea
FROM femsa_grafo_ecdf_detalle
ORDER BY fecha_contable DESC, asiento_id, familia_cargo, familia_abono LIMIT 100;
