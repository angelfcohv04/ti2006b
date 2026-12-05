"""Carga los libros en SQLite y escribe resultados agregados.

Instalación: python -m pip install openpyxl
Uso: python explorar_etapa2.py RUTA_AL_LIBRO.xlsx [--ficha RUTA_A_LA_FICHA.xlsx]
"""

import argparse
from datetime import date, datetime
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from pathlib import Path
import sqlite3

from openpyxl import load_workbook


ARCHIVO_SQL = Path(__file__).with_name("etapa2.sql")
FICHA_FEMSA = "Entendimiento_Financiera_Incumplimiento Contable.xlsx"
CATALOGOS = {
    "Cat_Cuentas": "txtAccNo",
    "Cat_TiposDoc": "txtDocType",
    "Cat_Sociedades": "txtCia",
    "Cat_Usuarios": "txtUserId",
}


def identificador(texto):
    return '"' + texto.replace('"', '""') + '"'


def limpia(valor):
    return (str(valor).strip() or None) if valor is not None else None


def fecha_iso(valor):
    texto = limpia(valor)
    if texto is None:
        return None
    for formato in ("%Y%m%d", "%Y-%m-%d", "%Y-%m-%d %H:%M:%S"):
        try:
            fecha = datetime.strptime(texto, formato)
            if fecha.strftime(formato) == texto:
                return fecha.date().isoformat()
        except ValueError:
            continue
    return None


def centavos(valor):
    try:
        cantidad = Decimal(str(valor))
        return int((cantidad * 100).quantize(Decimal(1), rounding=ROUND_HALF_UP))
    except (InvalidOperation, OverflowError, ValueError):
        return None


def valor_sql(valor):
    if isinstance(valor, (date, datetime)):
        return valor.isoformat(sep=" ") if isinstance(valor, datetime) else valor.isoformat()
    return valor


def importar_hoja(conexion, tabla, filas, encabezados, primera_fila):
    if (
        any(not isinstance(campo, str) or not campo.strip() for campo in encabezados)
        or len(set(encabezados)) != len(encabezados)
    ):
        raise ValueError(f"Encabezados vacíos o repetidos en {tabla}")
    campos = ", ".join(identificador(campo) for campo in encabezados)
    parametros = ", ".join("?" for _ in range(len(encabezados) + 1))
    sentencia = f"INSERT INTO {identificador(tabla)} VALUES ({parametros})"
    conexion.execute(f"CREATE TABLE {identificador(tabla)} (fila_excel INTEGER PRIMARY KEY, {campos})")
    conexion.executemany(
        sentencia,
        (
            (indice, *(valor_sql(valor) for valor in fila))
            for indice, fila in enumerate(filas, start=primera_fila)
            if any(valor is not None for valor in fila)
        ),
    )


def importar_libro(conexion, ruta):
    libro = load_workbook(ruta, read_only=True, data_only=True)
    try:
        for nombre in ("Registros", *CATALOGOS):
            filas = libro[nombre].values
            importar_hoja(conexion, f"raw_{nombre}", filas, next(filas), 2)
    finally:
        libro.close()


def importar_ficha(conexion, ruta):
    libro = load_workbook(ruta, read_only=True, data_only=True)
    try:
        # La ficha usa posiciones A/B/C y empieza con una fila de título.
        importar_hoja(conexion, "raw_Entendimiento", libro["Entendimiento"].values, ("A", "B", "C"), 1)
    finally:
        libro.close()


def validar_catalogos(conexion):
    for tabla, clave in CATALOGOS.items():
        clave_sql = identificador(clave)
        repetidas = conexion.execute(
            f"""SELECT COUNT(*) FROM (
                SELECT limpia({clave_sql})
                FROM {identificador(f"raw_{tabla}")}
                WHERE limpia({clave_sql}) IS NOT NULL
                GROUP BY limpia({clave_sql})
                HAVING COUNT(*) > 1
            )"""
        ).fetchone()[0]
        if repetidas:
            raise ValueError(f"El catálogo {tabla} tiene {repetidas} claves repetidas.")


def perfil_columnas(conexion, tabla):
    tabla_sql = identificador(tabla)
    columnas = [columna["name"] for columna in conexion.execute(f"PRAGMA table_info({tabla_sql})")]
    for campo in columnas[1:]:
        valor = identificador(campo)
        perfil = conexion.execute(
            f"""SELECT COUNT(*) AS filas,
                       SUM(limpia({valor}) IS NULL) AS vacias,
                       COUNT(DISTINCT CASE WHEN limpia({valor}) IS NOT NULL THEN {valor} END) AS distintas,
                       GROUP_CONCAT(DISTINCT CASE WHEN limpia({valor}) IS NOT NULL THEN typeof({valor}) END) AS tipos,
                       SUM(limpia({valor}) IN ('#VALUE!', '#REF!', '#DIV/0!', '#N/A', '#NAME?', '#NUM!', '#NULL!'))
                           AS errores_excel
                FROM {tabla_sql}"""
        ).fetchone()
        yield campo, *perfil


def escribir_evidencia(conexion, ruta, insumos, tablas):
    with ruta.open("w", encoding="utf-8", newline="") as salida:
        def linea(texto=""):
            print(texto, file=salida)

        def consultar(titulo, consulta):
            linea(titulo)
            cursor = conexion.execute(consulta)
            linea("\t".join(columna[0] for columna in cursor.description))
            for fila in cursor:
                linea("\t".join(str(valor) if valor is not None else "N/D" for valor in fila))
            linea()

        linea("FEMSA | Exploración y tratamiento de datos")
        linea(f"SQLite {sqlite3.sqlite_version}")
        linea("Libros: " + ", ".join(insumos))
        linea("Los resultados son agregados. Las tablas de detalle viven en memoria durante la ejecución.")
        linea()
        linea("IMPORTACIÓN")
        linea("Hoja\tFilas importadas\tColumnas de origen")
        for tabla in tablas:
            nombre_sql = identificador(tabla)
            filas = conexion.execute(f"SELECT COUNT(*) FROM {nombre_sql}").fetchone()[0]
            columnas = len(conexion.execute(f"PRAGMA table_info({nombre_sql})").fetchall()) - 1
            linea(f"{tabla.removeprefix('raw_')}\t{filas}\t{columnas}")
        linea()
        linea("CONTROLES SQL | movimientos y asientos")
        for vista in ("controles_calidad", "controles_asiento"):
            resumen = conexion.execute(f"SELECT * FROM {vista}").fetchone()
            for campo in resumen.keys():
                linea(f"{campo}: {resumen[campo]}")
        duplicadas = conexion.execute("SELECT COUNT(*) FROM claves_linea_repetidas").fetchone()[0]
        linea(f"claves_linea_repetidas: {duplicadas}")
        linea()
        consultar(
            "CAPTURAS CON FECHA POSTERIOR AL CORTE DE LA BASE CONTABLE",
            """SELECT COUNT(*) AS lineas
               FROM movimientos_preparados
               WHERE fecha_registro > (SELECT MAX(fecha_contabilizacion) FROM movimientos_preparados)""",
        )
        consultar(
            "CAPTURAS CON FECHA POSTERIOR A FechaBaja | estatus Baja",
            """SELECT COUNT(*) AS lineas, (SELECT COUNT(*) FROM (
                    SELECT sociedad, ejercicio, documento FROM movimientos_preparados
                    WHERE upper(estatus_usuario) = 'BAJA' AND fecha_registro > fecha_baja
                    GROUP BY sociedad, ejercicio, documento
               )) AS asientos
               FROM movimientos_preparados
               WHERE upper(estatus_usuario) = 'BAJA' AND fecha_registro > fecha_baja""",
        )
        consultar(
            "CÓDIGOS A/M Y ORIGEN DEL TIPO DE DOCUMENTO | confirmar semántica",
            """SELECT tipo_afectacion, origen_tipo, COUNT(*) AS lineas
               FROM movimientos_preparados
               GROUP BY tipo_afectacion, origen_tipo ORDER BY tipo_afectacion, origen_tipo""",
        )
        consultar(
            "MONEDAS | conteo de líneas",
            """SELECT moneda, COUNT(*) AS lineas
               FROM movimientos_preparados GROUP BY moneda ORDER BY lineas DESC""",
        )
        consultar(
            "PERIODOS CONTABLES | conteo de líneas",
            """SELECT ejercicio, periodo, COUNT(*) AS lineas
               FROM movimientos_preparados
               GROUP BY ejercicio, periodo ORDER BY ejercicio, CAST(periodo AS INTEGER)""",
        )
        linea("PERFIL POR COLUMNA | SQL")
        for tabla in tablas:
            linea(tabla.removeprefix("raw_"))
            linea("Campo\tFilas\tVacías\tDistintas no vacías\tTipos SQLite presentes\tErrores de Excel")
            for valores in perfil_columnas(conexion, tabla):
                linea("\t".join(str(valor) if valor is not None else "-" for valor in valores))
            linea()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("excel", type=Path, help="Libro AnalisisDeRegistros_Datos.xlsx")
    parser.add_argument("--ficha", type=Path, help="Ficha narrativa adicional del reto")
    parser.add_argument("--salida", type=Path, default=Path(__file__).with_name("evidencia_sql.txt"))
    argumentos = parser.parse_args()
    ficha_vecina = argumentos.excel.with_name(FICHA_FEMSA)
    ficha = argumentos.ficha or (ficha_vecina if ficha_vecina.is_file() else None)
    tablas = [f"raw_{hoja}" for hoja in ("Registros", *CATALOGOS)]
    insumos = [argumentos.excel.name]
    conexion = sqlite3.connect(":memory:")
    conexion.row_factory = sqlite3.Row
    try:
        conexion.create_function("limpia", 1, limpia, deterministic=True)
        conexion.create_function("fecha_iso", 1, fecha_iso, deterministic=True)
        conexion.create_function("centavos", 1, centavos, deterministic=True)
        importar_libro(conexion, argumentos.excel)
        if ficha is not None:
            importar_ficha(conexion, ficha)
            tablas.append("raw_Entendimiento")
            insumos.append(ficha.name)
        validar_catalogos(conexion)
        conexion.executescript(ARCHIVO_SQL.read_text(encoding="utf-8"))
        escribir_evidencia(conexion, argumentos.salida, insumos, tablas)
        control = conexion.execute("SELECT * FROM controles_calidad").fetchone()
        if control["lineas_importadas"] != control["lineas_preparadas"]:
            raise RuntimeError("La preparación cambió la cantidad de líneas.")
        print(f"Evidencia guardada en {argumentos.salida.resolve()}")
    finally:
        conexion.close()


if __name__ == "__main__":
    main()
