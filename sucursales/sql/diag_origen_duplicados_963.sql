-- ═══════════════════════════════════════════════════════════════════════
-- MDP FLORIDA (963) — ¿qué vuelve a cargar los duplicados después de limpiarlos?
-- Todo de lectura.
--
-- 24/11/2026: tercer reclamo. Tablero 27.800.140 vs. real ~20.891.000:
-- diferencia ≈ 6,91M, los mismos duplicados del 01–11/11 que ya se borraron.
-- Hipótesis: la carga nocturna de franquicias BORRA Y RECARGA los últimos
-- N días (las cargas de BI_PROMOCIONES lo hacen con 30 días) desde una tabla /
-- vista de origen en XL-LAKERBIS que YA tiene la venta de 963 duplicada.
-- Cada noche vuelve a meter las copias → limpiar en XL-APPS no alcanza.
-- ═══════════════════════════════════════════════════════════════════════


-- ── A) En XL-APPS / POWER_BI_CONTROL_FRANQUICIAS ───────────────────────
USE [POWER_BI_CONTROL_FRANQUICIAS];

-- A.1) ¿Son los mismos duplicados de siempre? (sobrante por día, 01/11 → hoy)
WITH d AS (
    SELECT FECHA, N_COMP, COD_ARTICU, COD_VENDED, IMPORTE, CANTIDAD, COUNT(*) AS veces
    FROM dbo.BI_SALES_SUCURSALES WITH (NOLOCK)
    WHERE NRO_SUCURS = 963 AND FECHA >= '2026-11-01'
    GROUP BY FECHA, N_COMP, COD_ARTICU, COD_VENDED, IMPORTE, CANTIDAD
)
SELECT FECHA, SUM(IMPORTE * veces) AS tablero, SUM(IMPORTE) AS real,
       SUM(IMPORTE * (veces - 1)) AS sobrante
FROM d
GROUP BY ROLLUP(FECHA)
ORDER BY GROUPING(FECHA), FECHA;


-- ── B) En XL-LAKERBIS (donde corren los jobs de carga) ─────────────────

-- B.1) Jobs y pasos que tocan las tablas de ventas de franquicias,
--      con su último horario de ejecución.
SELECT j.name AS job, s.step_id, s.step_name, s.database_name,
       LEFT(s.command, 300) AS comando,
       s.last_run_date, s.last_run_time
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.sysjobsteps s ON s.job_id = j.job_id
WHERE s.command LIKE '%BI_SALES_SUCURSALES%'
   OR s.command LIKE '%BI_SALES_TOTAL_TICKETS%'
   OR s.command LIKE '%FRANQUICIAS%'
   OR s.database_name LIKE '%FRANQUICIAS%'
ORDER BY j.name, s.step_id;

-- B.2) Procedimientos y vistas de FRANQUICIAS_LAKERS que mencionan esas
--      tablas. Copiar la definición completa del SP que carga
--      BI_SALES_SUCURSALES y pasármela (OBJECT_DEFINITION o sp_helptext).
USE [FRANQUICIAS_LAKERS];
SELECT o.type_desc, OBJECT_SCHEMA_NAME(o.object_id) + '.' + o.name AS objeto, o.modify_date
FROM sys.sql_modules m
JOIN sys.objects o ON o.object_id = m.object_id
WHERE m.definition LIKE '%BI_SALES_SUCURSALES%'
   OR m.definition LIKE '%BI_SALES_TOTAL_TICKETS%'
ORDER BY o.type_desc, o.name;

-- B.3) Con el nombre que salga de B.2, ver la definición:
-- EXEC sp_helptext 'dbo.<NOMBRE_DEL_SP>';
-- Lo que importa: (1) cuántos días borra y recarga, (2) de qué tabla/vista
-- lee, (3) cómo arma NRO_SUCURS (¿mapea 748 / 925 → 963?).

-- ═══════════════════════════════════════════════════════════════════════
-- RESULTADOS 24/11/2026
--  · A.1: mismos duplicados (6.911.120, solo 01–11/11); 12–23/11 limpios.
--  · B.1: vacío. Raro: cualquier paso que ejecute esos SP matchearía.
--    Probable: el usuario solo ve sus propios jobs en msdb (sin sysadmin),
--    o la carga se dispara desde otro servidor / programador.
--  · B.2: en FRANQUICIAS_LAKERS están
--      SJ_SP_BI_SALES_SUCURSALES              (mod. 23/06/2026)
--      SJ_SP_BI_SALES_TOTAL_TICKETS           (mod. 18/08/2026)
--      SJ_SP_BI_REPROCESO_GENERAL_FRANQUICIAS (mod. 18/06/2026)  ← sospechoso
--      VIEW BI_SALES_SUCURSALES               (mod. 18/09/2026)
--      VIEW BI_SALES_TOTAL_TICKETS            (mod. 18/09/2026)
-- ═══════════════════════════════════════════════════════════════════════

-- C.1) Definiciones (en XL-LAKERBIS / FRANQUICIAS_LAKERS). sp_helptext
--      devuelve una fila por línea: seleccionar toda la columna y copiar.
USE [FRANQUICIAS_LAKERS];
EXEC sp_helptext 'dbo.SJ_SP_BI_REPROCESO_GENERAL_FRANQUICIAS';
EXEC sp_helptext 'dbo.SJ_SP_BI_SALES_SUCURSALES';
EXEC sp_helptext 'dbo.SJ_SP_BI_SALES_TOTAL_TICKETS';
EXEC sp_helptext 'dbo.BI_SALES_SUCURSALES';      -- la vista

-- C.2) ¿La VISTA de origen ya trae a 963 duplicado? Si "renglones" es el
--      doble de "distintos" del 01 al 11/11, el problema está en la vista
--      (o en las tablas de Tango que lee), no en el SP de carga.
SELECT CAST(FECHA AS DATE) AS dia, COUNT(*) AS renglones,
       COUNT(DISTINCT CONCAT(N_COMP, '|', COD_ARTICU, '|', IMPORTE, '|', CANTIDAD)) AS distintos,
       SUM(IMPORTE) AS importe
FROM dbo.BI_SALES_SUCURSALES WITH (NOLOCK)
WHERE NRO_SUCURS = 963 AND FECHA >= '2026-11-01' AND FECHA < '2026-11-13'
GROUP BY CAST(FECHA AS DATE)
ORDER BY dia;

-- ═══════════════════════════════════════════════════════════════════════
-- RESULTADOS C.1 (24/11/2026)
--  · SJ_SP_BI_SALES_TOTAL_TICKETS: DELETE en [XL-APPS] de los últimos 30 días
--    (por defecto) + INSERT desde la vista local. SJ_SP_BI_SALES_SUCURSALES
--    salió vacío en el pegado; se asume el mismo patrón (confirmar).
--    → Cada corrida pisa cualquier limpieza hecha en XL-APPS.
--  · SJ_SP_BI_REPROCESO_GENERAL_FRANQUICIAS solo encadena los 4 SP.
--  · VISTA BI_SALES_SUCURSALES: lee CTA02/CTA03/CTA34 de FRANQUICIAS_LAKERS y
--    arma NRO_SUCURS = COALESCE(NRO_SUC_ACTUAL, NRO_SUC_MADRE, NRO_SUCURSAL)
--    desde RO_SUCURSALES_LAKERS_CON_REEMPLAZOS. 748 tiene NRO_SUC_MADRE = 963.
--    HIPÓTESIS: entre el 01 y el 11/11 los mismos comprobantes están en CTA02
--    con DOS NRO_SUCURS (p. ej. 963 y 748); la vista los junta a los dos
--    bajo 963. Encaja con las copias que difieren en cuotas / medio de pago:
--    la cobranza (CTA34) se cruza por el NRO_SUCURS ORIGINAL, así que cada
--    copia levanta su propia cobranza.
-- ═══════════════════════════════════════════════════════════════════════

-- D.1) Maestro de reemplazos: cómo mapea cada código del local.
--      Más de una fila por NRO_SUCURSAL también duplicaría todo.
SELECT NRO_SUCURSAL, NRO_SUC_MADRE, NRO_SUC_ACTUAL, COD_CLIENT, DESC_SUCURSAL, CANAL
FROM [LOCALES_LAKERS].dbo.RO_SUCURSALES_LAKERS_CON_REEMPLAZOS
WHERE NRO_SUCURSAL IN (963, 748, 925, 964)
   OR NRO_SUC_MADRE IN (963, 748, 925)
   OR NRO_SUC_ACTUAL IN (963, 748, 925);

-- D.2) CLAVE: ¿bajo qué NRO_SUCURS ORIGINAL están los comprobantes de 963
--      en Tango? Si del 01 al 11/11 aparecen dos sucursales con la misma
--      cantidad de comprobantes, está confirmado.
SELECT A.NRO_SUCURS AS nro_sucurs_tango, CAST(A.FECHA_EMIS AS DATE) AS dia,
       COUNT(*) AS comprobantes,
       MIN(A.N_COMP) AS primer_comp, MAX(A.N_COMP) AS ultimo_comp
FROM dbo.CTA02 A WITH (NOLOCK)
WHERE A.NRO_SUCURS IN (963, 748, 925)
  AND A.FECHA_EMIS >= '2026-10-28' AND A.FECHA_EMIS < '2026-11-15'
  AND A.ESTADO <> 'ANU'
GROUP BY A.NRO_SUCURS, CAST(A.FECHA_EMIS AS DATE)
ORDER BY dia, nro_sucurs_tango;

-- D.3) El mismo comprobante bajo más de una sucursal (o repetido en CTA02).
SELECT A.T_COMP, A.N_COMP, COUNT(*) AS veces,
       STRING_AGG(CAST(A.NRO_SUCURS AS VARCHAR(10)), ',') AS sucursales,
       MIN(A.FECHA_EMIS) AS fecha
FROM dbo.CTA02 A WITH (NOLOCK)
WHERE A.NRO_SUCURS IN (963, 748, 925)
  AND A.FECHA_EMIS >= '2026-11-01' AND A.FECHA_EMIS < '2026-11-13'
GROUP BY A.T_COMP, A.N_COMP
HAVING COUNT(*) > 1
ORDER BY A.N_COMP;

-- D.4) Si D.3 viene vacío: ¿los renglones están repetidos dentro de CTA03?
SELECT B.NRO_SUCURS, B.T_COMP, B.N_COMP, B.N_RENGL_V, COUNT(*) AS veces
FROM dbo.CTA03 B WITH (NOLOCK)
WHERE B.NRO_SUCURS IN (963, 748, 925)
  AND B.N_COMP BETWEEN 'B0001900026777' AND 'B0001900026868'
GROUP BY B.NRO_SUCURS, B.T_COMP, B.N_COMP, B.N_RENGL_V
HAVING COUNT(*) > 1
ORDER BY B.N_COMP, B.N_RENGL_V;

-- D.5) Confirmar el SP de ventas (salió vacío en el pegado anterior):
--      ¿también borra y recarga 30 días en [XL-APPS]?
SELECT OBJECT_DEFINITION(OBJECT_ID('dbo.SJ_SP_BI_SALES_SUCURSALES')) AS definicion;

-- C.3) Quién ejecuta el reproceso y cuándo: si C.1 muestra que lo llama
--      otro SP o un job, esto ayuda. Requiere permiso de lectura en msdb;
--      si sale vacío otra vez, pedirlo a quien administra XL-LAKERBIS.
SELECT j.name AS job, j.enabled, s.step_id, s.step_name, s.database_name,
       LEFT(s.command, 300) AS comando
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.sysjobsteps s ON s.job_id = j.job_id
WHERE s.command LIKE '%REPROCESO%' OR s.command LIKE '%SJ_SP_BI_SALES%';
