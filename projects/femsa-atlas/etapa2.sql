-- SQLite: tablas raw_* creadas al importar el Excel con explorar_etapa2.py.
-- Las funciones limpia(), fecha_iso() y centavos() se registran en esa conexión.
-- Los originales quedan en raw_*. El resultado conserva la fila de Excel.

CREATE TABLE movimientos_preparados AS
WITH normalizados AS MATERIALIZED (
    SELECT fila_excel,
           limpia(txtCia) AS sociedad,
           limpia(txtYear) AS ejercicio,
           limpia(txtPeriod) AS periodo,
           limpia(txtDocNo) AS documento,
           limpia(txtBatchNo) AS linea_asiento,
           limpia(txtAccNo) AS cuenta,
           limpia(txtDocType) AS tipo_documento,
           limpia(txtTpAfec) AS tipo_afectacion,
           limpia(txtUserId) AS usuario,
           limpia("txt_D/H") AS debe_haber,
           upper(limpia(txtCurncy)) AS moneda,
           fecha_iso(txtGLcreate) AS fecha_registro,
           fecha_iso(datGLdate) AS fecha_contabilizacion,
           centavos(varAmt) AS importe_local_centavos,
           centavos(valAmt_mxp) AS importe_mxn_centavos,
           limpia(txtUnitNo) AS unidad_valor,
           limpia(txtUnit) AS unidad
    FROM raw_Registros
), cuentas AS MATERIALIZED (
    SELECT limpia(txtAccNo) AS cuenta, limpia(txtAccDesc) AS cuenta_nombre,
           limpia(Rubro) AS rubro, limpia(Naturaleza) AS naturaleza
    FROM raw_Cat_Cuentas
), sociedades AS MATERIALIZED (
    SELECT limpia(txtCia) AS sociedad, limpia(Sociedad) AS sociedad_nombre,
           limpia(Pais) AS pais, upper(limpia(Moneda)) AS moneda_sociedad
    FROM raw_Cat_Sociedades
), tipos AS MATERIALIZED (
    SELECT limpia(txtDocType) AS tipo_documento, limpia(Descripcion) AS tipo_nombre,
           limpia(Origen) AS origen_tipo
    FROM raw_Cat_TiposDoc
), usuarios AS MATERIALIZED (
    SELECT limpia(txtUserId) AS usuario, limpia(Area) AS area,
           limpia(txtCia) AS sociedad_usuario, limpia(Estatus) AS estatus_usuario,
           fecha_iso(FechaBaja) AS fecha_baja, limpia(TipoUsuario) AS tipo_usuario
    FROM raw_Cat_Usuarios
)
SELECT n.*, c.cuenta_nombre, c.rubro, c.naturaleza, s.sociedad_nombre, s.pais,
       s.moneda_sociedad, t.tipo_nombre, t.origen_tipo, u.area, u.sociedad_usuario,
       u.estatus_usuario, u.fecha_baja, u.tipo_usuario,
       CAST(julianday(n.fecha_registro) - julianday(n.fecha_contabilizacion) AS INTEGER) AS dias_entre_fechas,
       CASE WHEN n.fecha_registro IS NOT NULL AND n.fecha_contabilizacion IS NOT NULL
            THEN substr(n.fecha_registro, 1, 7) > substr(n.fecha_contabilizacion, 1, 7)
       END AS captura_despues_de_periodo,
       CASE WHEN n.fecha_contabilizacion IS NOT NULL
                  AND n.ejercicio GLOB '[0-9][0-9][0-9][0-9]'
                  AND n.periodo IN ('1','2','3','4','5','6','7','8','9','01','02','03','04','05','06','07','08','09','10','11','12')
            THEN substr(n.fecha_contabilizacion, 1, 7)
                 <> n.ejercicio || '-' || printf('%02d', CAST(n.periodo AS INTEGER))
       END AS dev_periodo_contable,
       n.unidad_valor IS NOT NULL AND n.unidad IS NOT NULL AS tiene_unidad,
       c.cuenta IS NOT NULL AND s.sociedad IS NOT NULL
           AND t.tipo_documento IS NOT NULL AND u.usuario IS NOT NULL AS tiene_cruce_catalogos,
       CASE WHEN n.debe_haber = 'S' THEN n.importe_local_centavos
            WHEN n.debe_haber = 'H' THEN 0 END AS debe_local_centavos,
       CASE WHEN n.debe_haber = 'H' THEN -n.importe_local_centavos
            WHEN n.debe_haber = 'S' THEN 0 END AS haber_local_centavos
FROM normalizados n
LEFT JOIN cuentas c ON c.cuenta = n.cuenta
LEFT JOIN sociedades s ON s.sociedad = n.sociedad
LEFT JOIN tipos t ON t.tipo_documento = n.tipo_documento
LEFT JOIN usuarios u ON u.usuario = n.usuario;

-- Solo forman un asiento las líneas con una clave completa.
-- El balance local requiere una sola moneda y todos los importes presentes.
CREATE TABLE asientos_preparados AS
SELECT sociedad, ejercicio, documento, COUNT(*) AS lineas,
       COUNT(DISTINCT moneda) AS monedas,
       CASE WHEN COUNT(DISTINCT moneda) = 1
                  AND COUNT(moneda) = COUNT(*)
                  AND COUNT(importe_local_centavos) = COUNT(*)
            THEN SUM(importe_local_centavos) END AS saldo_local_centavos,
       CASE WHEN COUNT(importe_mxn_centavos) = COUNT(*)
            THEN SUM(importe_mxn_centavos) END AS saldo_mxn_centavos,
       CASE WHEN COUNT(DISTINCT moneda) = 1 AND COUNT(moneda) = COUNT(*)
                  AND COUNT(debe_local_centavos) = COUNT(*)
            THEN SUM(debe_local_centavos) END AS base_debe_local_centavos,
       CASE WHEN COUNT(DISTINCT moneda) = 1 AND COUNT(moneda) = COUNT(*)
                  AND COUNT(haber_local_centavos) = COUNT(*)
            THEN SUM(haber_local_centavos) END AS base_haber_local_centavos
FROM movimientos_preparados
WHERE sociedad IS NOT NULL AND ejercicio IS NOT NULL AND documento IS NOT NULL
GROUP BY sociedad, ejercicio, documento;

CREATE VIEW controles_calidad AS
SELECT (SELECT COUNT(*) FROM raw_Registros) AS lineas_importadas,
       COUNT(*) AS lineas_preparadas,
       (SELECT COUNT(*) FROM asientos_preparados) AS asientos,
       COUNT(DISTINCT documento) AS numeros_documento_distintos,
       (SELECT COUNT(*) FROM raw_Cat_Sociedades) AS sociedades_catalogo,
       COUNT(DISTINCT sociedad) AS sociedades_observadas,
       SUM(NOT tiene_cruce_catalogos) AS lineas_sin_cruce_catalogos,
       SUM(unidad_valor IS NULL AND unidad IS NULL) AS lineas_sin_ambos_campos_unidad,
       SUM((unidad_valor IS NULL) <> (unidad IS NULL)) AS lineas_unidad_parcial,
       SUM(fecha_registro IS NULL) AS fechas_registro_ausentes_o_invalidas,
       SUM(fecha_contabilizacion IS NULL) AS fechas_contables_ausentes_o_invalidas,
       SUM(importe_local_centavos IS NULL) AS importes_locales_ausentes_o_invalidos,
       SUM(importe_mxn_centavos IS NULL) AS importes_mxn_ausentes_o_invalidos,
       SUM(dev_periodo_contable) AS lineas_con_periodo_contable_discordante,
       SUM(captura_despues_de_periodo) AS lineas_capturadas_despues_de_su_mes_contable,
       SUM(fecha_registro < fecha_contabilizacion) AS lineas_capturadas_antes_de_su_fecha_contable,
       SUM(substr(fecha_registro, 1, 4) > ejercicio) AS lineas_capturadas_en_ejercicio_posterior,
       SUM(sociedad_usuario <> sociedad) AS lineas_con_sociedad_usuario_distinta,
       SUM(upper(tipo_usuario) = 'SISTEMA' AND sociedad_usuario <> sociedad)
           AS lineas_sistema_con_sociedad_usuario_distinta,
       SUM(upper(estatus_usuario) = 'BAJA' AND fecha_registro > fecha_baja)
           AS lineas_capturadas_despues_de_fecha_baja,
       SUM(moneda <> moneda_sociedad) AS lineas_con_moneda_distinta_del_catalogo,
       SUM((debe_haber = 'S' AND importe_local_centavos < 0)
           OR (debe_haber = 'H' AND importe_local_centavos > 0)) AS lineas_con_signo_incompatible,
       SUM(sociedad IS NULL OR ejercicio IS NULL OR documento IS NULL OR linea_asiento IS NULL)
           AS lineas_con_clave_incompleta,
       MIN(fecha_contabilizacion) AS fecha_contable_min,
       MAX(fecha_contabilizacion) AS fecha_contable_max,
       MIN(fecha_registro) AS fecha_registro_min,
       MAX(fecha_registro) AS fecha_registro_max
FROM movimientos_preparados;

CREATE VIEW controles_asiento AS
SELECT COUNT(*) AS asientos_preparados,
       SUM(monedas > 1) AS asientos_con_monedas_multiples,
       SUM(saldo_local_centavos IS NULL) AS asientos_sin_saldo_local_comparable,
       SUM(saldo_local_centavos = 0) AS asientos_con_saldo_local_cero,
       SUM(saldo_mxn_centavos IS NULL) AS asientos_sin_saldo_mxn_comparable,
       SUM(saldo_mxn_centavos = 0) AS asientos_con_saldo_mxn_cero,
       SUM(ABS(saldo_mxn_centavos) = 1) AS asientos_con_diferencia_un_centavo_mxn,
       SUM(ABS(saldo_mxn_centavos) > 1) AS asientos_con_diferencia_mayor_un_centavo_mxn,
       MAX(ABS(saldo_mxn_centavos)) AS max_diferencia_centavos_mxn
FROM asientos_preparados;

-- Validación de unicidad sobre los cuatro campos de la clave de línea.
CREATE VIEW claves_linea_repetidas AS
SELECT sociedad, ejercicio, documento, linea_asiento, COUNT(*) AS repeticiones
FROM movimientos_preparados
WHERE sociedad IS NOT NULL AND ejercicio IS NOT NULL AND documento IS NOT NULL
      AND linea_asiento IS NOT NULL
GROUP BY sociedad, ejercicio, documento, linea_asiento
HAVING COUNT(*) > 1;
