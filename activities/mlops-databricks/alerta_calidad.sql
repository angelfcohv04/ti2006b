-- Umbral de la alerta: incidencias > 0.
-- Sin un control publicado, incidencias también vale 1.
SELECT COALESCE((
    SELECT CASE
             WHEN calidad_ok AND filas_originales = 200 AND filas_analizadas = 199
                  AND importes_faltantes = 1 AND filas_por_canal = filas_analizadas
             THEN 0 ELSE 1
           END
    FROM workspace.mlops_a00839859.stats_quality
    ORDER BY registrado_en DESC
    LIMIT 1
), 1) AS incidencias;
