USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- diag_items_no_pickeables.sql
-- Pedido de logística (02/12/2026): "Uniformes Dama", "Gráficas" y
-- "Tarjetones" suelen NO asignarse porque no los pickea el equipo, así
-- que figuran pendientes en sistema aunque en la realidad se cumplen.
-- Propuesta: quitarlos del análisis o darlos por cumplidos.
--
-- 1ª corrida (02/12/2026): NO son rubros. Son artículos sueltos (la
-- mayoría XPAK*, rubro PACKAGING). Se identifican por COD_ARTICU:
--   Uniformes Dama : XPAKUF-001  UNIFORMES XL-DAMA
--   Gráficas       : XPAKGR-000..022, SPAKGR-000
--   Tarjetones     : XPAKTJ-010 (DDM), XPAKVS-015 (DDM), XPAKVS-021
--                    (Navidad), XPAKVS-029 (Disney), XP-PA-TDI (c/dirección)
-- #ART tiene también candidatos dudosos con INCLUIR = 0 (otros uniformes,
-- tarjetas de liquidación, packaging gráfica) para verlos en el bloque 1
-- sin que entren al impacto. Cambiar INCLUIR según lo que dé el bloque 1.
--
--   1. % remitido por artículo (candidatos + resto de PACKAGING)
--   2. Impacto en Eficiencia / pedidos completos / Pérdida $ (3 escenarios)
--   3. Muestra de pedidos que hoy son PARCIAL solo por estos ítems
--
-- COD_ARTICU / RUBRO vienen en Latin1_General_BIN: las comparaciones
-- fuerzan Modern_Spanish_CI_AI.
-- ============================================================

DECLARE @DESDE DATE = '2026-09-01';
DECLARE @HASTA DATE = '2026-11-30';

IF OBJECT_ID('tempdb..#ART') IS NOT NULL DROP TABLE #ART;
CREATE TABLE #ART (PATRON NVARCHAR(50), GRUPO NVARCHAR(30), INCLUIR BIT);
INSERT INTO #ART VALUES
    -- Pedidos por logística
    (N'XPAKUF-001%', N'UNIFORMES DAMA', 1),
    (N'XPAKGR-%',    N'GRAFICAS',       1),
    (N'SPAKGR-%',    N'GRAFICAS',       1),
    (N'XPAKTJ-010%', N'TARJETONES',     1),
    (N'XPAKVS-015%', N'TARJETONES',     1),
    (N'XPAKVS-021%', N'TARJETONES',     1),
    (N'XPAKVS-029%', N'TARJETONES',     1),
    (N'XP-PA-TDI%',  N'TARJETONES',     1),
    (N'SP-PA-TDI%',  N'TARJETONES',     1),
    -- Candidatos a confirmar (no entran al impacto)
    (N'XPAKUF-%',    N'? OTROS UNIFORMES', 0),
    (N'SPAKUF-%',    N'? OTROS UNIFORMES', 0),
    (N'XPAKTJ-%',    N'? TARJETAS',        0),
    (N'XP-PA-TFF%',  N'? TARJETAS',        0),
    (N'XP-PA-G%',    N'? PACKAGING GRAF.', 0),
    (N'XP-PA-NAV%',  N'? PACKAGING GRAF.', 0),
    (N'XP-PA-TUB%',  N'? PACKAGING GRAF.', 0),
    (N'XPAKVS-046%', N'? ADORNOS GRAFICA', 0),
    (N'XPAKVS-047%', N'? ADORNOS GRAFICA', 0);

-- ── Universo: renglones del período, marcados por artículo ───────────
-- Un artículo puede matchear un patrón de INCLUIR=1 y otro de 0
-- (XPAKUF-001 matchea XPAKUF-%): manda el de INCLUIR=1.
IF OBJECT_ID('tempdb..#U') IS NOT NULL DROP TABLE #U;
SELECT
    e.FECHA_PEDI, e.TALON_PED, e.NRO_PEDIDO, e.CANAL, e.TIPO_FACTURACION,
    e.RUBRO, LTRIM(RTRIM(e.COD_ARTICU)) AS COD_ARTICU,
    CAST(ISNULL(e.CANT_PEDID, 0) AS FLOAT) AS CANT_PEDID,   -- FLOAT: evita división entera
    CAST(ISNULL(e.CANT_PEND,  0) AS FLOAT) AS CANT_PEND,
    ISNULL(e.IMPORTE_PEDIDO, 0)    AS IMPORTE_PEDIDO,
    ISNULL(e.IMPORTE_PENDIENTE, 0) AS IMPORTE_PENDIENTE,
    a.GRUPO,
    ISNULL(CAST(a.INCLUIR AS INT), 0) AS NO_PICK
INTO #U
FROM dbo.BI_EFICIENCIA_LOGISTICA e
OUTER APPLY (
    SELECT TOP 1 x.GRUPO, x.INCLUIR
    FROM #ART x
    WHERE e.COD_ARTICU COLLATE Modern_Spanish_CI_AI LIKE x.PATRON COLLATE Modern_Spanish_CI_AI
    ORDER BY x.INCLUIR DESC
) a
WHERE e.FECHA_PEDI BETWEEN @DESDE AND @HASTA
  AND e.ESTADO_TANGO <> 'CANCELADO';

-- ── 1. % remitido por artículo ───────────────────────────────────────
-- Candidatos + todo el rubro PACKAGING (por si hay otro que no se pickea).
-- Si los de NO_PICK = 1 dan ~0% remitido, se confirma lo de logística.
SELECT
    ISNULL(GRUPO, '(resto PACKAGING)')                       AS GRUPO,
    NO_PICK,
    COD_ARTICU,
    MAX(RUBRO)                                               AS RUBRO,
    COUNT(DISTINCT CONCAT(TALON_PED, '-', NRO_PEDIDO))       AS PEDIDOS,
    SUM(CANT_PEDID)                                          AS UNID_PEDIDAS,
    SUM(CANT_PEND)                                           AS UNID_PENDIENTES,
    CAST(1.0 - SUM(CANT_PEND) / NULLIF(SUM(CANT_PEDID), 0) AS DECIMAL(6,4)) AS PCT_REMITIDO,
    SUM(IMPORTE_PENDIENTE)                                   AS IMPORTE_PENDIENTE
FROM #U
WHERE GRUPO IS NOT NULL
   OR RUBRO COLLATE Modern_Spanish_CI_AI LIKE N'%PACKAGING%'
GROUP BY ISNULL(GRUPO, '(resto PACKAGING)'), NO_PICK, COD_ARTICU
ORDER BY NO_PICK DESC, GRUPO, PCT_REMITIDO, COD_ARTICU;

-- ── 2. Impacto en los KPIs (criterio del SP de Eficiencia) ───────────
-- Tres escenarios, a nivel pedido:
--   ACTUAL    = como hoy
--   EXCLUIDOS = se borran esos renglones (fuera de numerador y denominador)
--   CUMPLIDOS = se dan por remitidos (CANT_PEND = 0) cuando aparecen
-- El ESTADO (SIN FACTURAR / COMPLETO / PARCIAL) se recalcula en cada uno.
;WITH P AS (
    SELECT FECHA_PEDI, TALON_PED, NRO_PEDIDO, CANAL,
           MAX(TIPO_FACTURACION) AS TIPO_FACTURACION,
           -- ACTUAL
           SUM(CANT_PEDID) AS PED_A,  SUM(CANT_PEND) AS PEND_A,
           SUM(IMPORTE_PENDIENTE) AS IMPP_A,
           -- EXCLUIDOS
           SUM(CASE WHEN NO_PICK = 0 THEN CANT_PEDID END)        AS PED_X,
           SUM(CASE WHEN NO_PICK = 0 THEN CANT_PEND  END)        AS PEND_X,
           SUM(CASE WHEN NO_PICK = 0 THEN IMPORTE_PENDIENTE END) AS IMPP_X,
           -- CUMPLIDOS
           SUM(CANT_PEDID)                                        AS PED_C,
           SUM(CASE WHEN NO_PICK = 0 THEN CANT_PEND ELSE 0 END)   AS PEND_C,
           SUM(CASE WHEN NO_PICK = 0 THEN IMPORTE_PENDIENTE ELSE 0 END) AS IMPP_C,
           MAX(NO_PICK) AS TIENE_NO_PICK
    FROM #U
    GROUP BY FECHA_PEDI, TALON_PED, NRO_PEDIDO, CANAL
), E AS (
    SELECT *,
        CASE WHEN PED_A = PEND_A THEN 'SIN FACTURAR' WHEN PEND_A = 0 THEN 'COMPLETO' ELSE 'PARCIAL' END AS EST_A,
        CASE WHEN PED_X IS NULL OR PED_X = 0 THEN 'SIN ITEMS'
             WHEN PED_X = PEND_X THEN 'SIN FACTURAR' WHEN PEND_X = 0 THEN 'COMPLETO' ELSE 'PARCIAL' END AS EST_X,
        CASE WHEN PED_C = PEND_C THEN 'SIN FACTURAR' WHEN PEND_C = 0 THEN 'COMPLETO' ELSE 'PARCIAL' END AS EST_C
    FROM P
)
SELECT
    ISNULL(TIPO_FACTURACION, '(NULL)') AS TIPO_FACTURACION,
    -- Eficiencia en unidades (excluye SIN FACTURAR, como el SP)
    CAST(1.0 - SUM(CASE WHEN EST_A <> 'SIN FACTURAR' THEN PEND_A END)
             / NULLIF(SUM(CASE WHEN EST_A <> 'SIN FACTURAR' THEN PED_A END), 0) AS DECIMAL(6,4)) AS EFI_ACTUAL,
    CAST(1.0 - SUM(CASE WHEN EST_X NOT IN ('SIN FACTURAR','SIN ITEMS') THEN PEND_X END)
             / NULLIF(SUM(CASE WHEN EST_X NOT IN ('SIN FACTURAR','SIN ITEMS') THEN PED_X END), 0) AS DECIMAL(6,4)) AS EFI_EXCLUIDOS,
    CAST(1.0 - SUM(CASE WHEN EST_C <> 'SIN FACTURAR' THEN PEND_C END)
             / NULLIF(SUM(CASE WHEN EST_C <> 'SIN FACTURAR' THEN PED_C END), 0) AS DECIMAL(6,4)) AS EFI_CUMPLIDOS,
    -- Pedidos completos
    SUM(CASE WHEN EST_A = 'COMPLETO' THEN 1 ELSE 0 END)  AS COMPLETOS_ACTUAL,
    SUM(CASE WHEN EST_X = 'COMPLETO' THEN 1 ELSE 0 END)  AS COMPLETOS_EXCLUIDOS,
    SUM(CASE WHEN EST_C = 'COMPLETO' THEN 1 ELSE 0 END)  AS COMPLETOS_CUMPLIDOS,
    SUM(CASE WHEN EST_A = 'PARCIAL' AND EST_C = 'COMPLETO' THEN 1 ELSE 0 END) AS PARCIAL_A_COMPLETO,
    SUM(CASE WHEN EST_A <> 'SIN FACTURAR' THEN 1 ELSE 0 END)                AS PEDIDOS_EN_KPI,
    SUM(TIENE_NO_PICK)                                                      AS PEDIDOS_CON_ITEM,
    -- Pérdida fact. $
    SUM(CASE WHEN EST_A <> 'SIN FACTURAR' THEN IMPP_A END)                  AS PERDIDA_ACTUAL,
    SUM(CASE WHEN EST_X NOT IN ('SIN FACTURAR','SIN ITEMS') THEN IMPP_X END) AS PERDIDA_EXCLUIDOS,
    SUM(CASE WHEN EST_C <> 'SIN FACTURAR' THEN IMPP_C END)                  AS PERDIDA_CUMPLIDOS
FROM E
GROUP BY ROLLUP(ISNULL(TIPO_FACTURACION, '(NULL)'))
ORDER BY GROUPING(ISNULL(TIPO_FACTURACION, '(NULL)')), TIPO_FACTURACION;

-- ── 3. Muestra: pedidos que hoy son PARCIAL solo por estos ítems ─────
;WITH P AS (
    SELECT TALON_PED, NRO_PEDIDO, MIN(FECHA_PEDI) AS FECHA_PEDI, MAX(CANAL) AS CANAL,
           SUM(CANT_PEDID) AS PED, SUM(CANT_PEND) AS PEND,
           SUM(CASE WHEN NO_PICK = 1 THEN CANT_PEND ELSE 0 END) AS PEND_NO_PICK
    FROM #U
    GROUP BY TALON_PED, NRO_PEDIDO
)
SELECT TOP 30 *
FROM P
WHERE PEND > 0 AND PEND < PED          -- hoy PARCIAL
  AND PEND = PEND_NO_PICK              -- todo lo pendiente es no pickeable
ORDER BY FECHA_PEDI DESC;

DROP TABLE #U; DROP TABLE #ART;
