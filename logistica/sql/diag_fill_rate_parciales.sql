USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- diag_fill_rate_parciales.sql
-- Fill Rate por 1ª recepción (RO_SP_FILL_RATE, 02/12/2026): para un día,
-- los pedidos de LOCALES PROPIOS y FRANQUICIAS con remito ese día que
-- NO llegaron completos en el primer despacho, con lo que salió en cada
-- guía. Sirve para ver con logística si se despachan por etapas a
-- propósito (Dist. Inicial) o si es faltante real.
--
-- Simplificado respecto del SP: no reparte por peso los artículos que
-- figuran en dos pedidos del mismo remito (~0,5% de los casos).
-- Remito sin fila en despacho → fecha del remito (como el SP, sin el
-- ajuste "viaja con la próxima guía").
-- ============================================================

DECLARE @FECHA DATE = '2026-11-30';

-- Pedidos de propios/franquicias con remito en el día
IF OBJECT_ID('tempdb..#P') IS NOT NULL DROP TABLE #P;
SELECT DISTINCT k.TALON_PED, k.NRO_PEDIDO
INTO #P
FROM dbo.BI_KPI_LOG_FACTURACION k
JOIN dbo.BI_FACTURACION_LOGISTICA f ON f.N_COMP = k.N_COMP AND f.COD_ARTICU = k.COD_ARTICU
WHERE k.FECHA_COMP = CONVERT(VARCHAR(10), @FECHA, 23)
  AND f.CANAL IN ('LOCALES PROPIOS', 'FRANQUICIAS');

-- Unidades por remito, con su fecha de recepción (guía)
IF OBJECT_ID('tempdb..#U') IS NOT NULL DROP TABLE #U;
SELECT k.TALON_PED, k.NRO_PEDIDO,
       LTRIM(RTRIM(k.N_COMP)) COLLATE DATABASE_DEFAULT AS N_COMP,
       MIN(CAST(f.FECHA_COMP AS DATE))                 AS FECHA_REMITO,
       MAX(f.CANAL)                                    AS CANAL,
       MAX(f.TIPO_FACTURACION)                         AS TIPO,
       SUM(CAST(f.CANTIDAD AS FLOAT))                  AS UNID
INTO #U
FROM (SELECT DISTINCT N_COMP, COD_ARTICU, TALON_PED, NRO_PEDIDO
      FROM dbo.BI_KPI_LOG_FACTURACION) k
JOIN #P p ON p.TALON_PED = k.TALON_PED AND p.NRO_PEDIDO = k.NRO_PEDIDO
JOIN dbo.BI_FACTURACION_LOGISTICA f ON f.N_COMP = k.N_COMP AND f.COD_ARTICU = k.COD_ARTICU
GROUP BY k.TALON_PED, k.NRO_PEDIDO, LTRIM(RTRIM(k.N_COMP));

IF OBJECT_ID('tempdb..#G') IS NOT NULL DROP TABLE #G;
SELECT u.*,
       COALESCE(g.FECHA_GUIA, CASE WHEN g.N_COMP IS NULL THEN u.FECHA_REMITO END) AS FECHA_REC,
       CASE WHEN g.N_COMP IS NULL THEN 'SIN FILA'
            WHEN g.FECHA_GUIA IS NULL THEN 'SIN GUIA' ELSE 'CON GUIA' END       AS SITUACION
INTO #G
FROM #U u
LEFT JOIN (
    SELECT LTRIM(RTRIM(d.N_COMP)) COLLATE DATABASE_DEFAULT AS N_COMP,
           MIN(CAST(d.FECHA_GUIA AS DATE))                 AS FECHA_GUIA
    FROM dbo.RO_T_DESPACHO_PEDIDOS d
    JOIN #P p ON p.NRO_PEDIDO = d.NRO_PEDIDO AND p.TALON_PED = d.TALON_PED
    GROUP BY LTRIM(RTRIM(d.N_COMP))
) g ON g.N_COMP = u.N_COMP;

-- Pedido: pedidas (BI_EFICIENCIA_LOGISTICA) y 1ª recepción
IF OBJECT_ID('tempdb..#R') IS NOT NULL DROP TABLE #R;
SELECT p.TALON_PED, LTRIM(RTRIM(p.NRO_PEDIDO)) AS NRO_PEDIDO,
       MAX(x.CANAL) AS CANAL, MAX(x.TIPO) AS TIPO, MAX(e.CLIENTE) AS CLIENTE,
       MAX(e.PED) AS UNID_PEDIDAS, MAX(e.PEND) AS UNID_PENDIENTES,
       MIN(x.FECHA_REC) AS REC1,
       COUNT(DISTINCT x.FECHA_REC) AS GUIAS
INTO #R
FROM #P p
JOIN #G x ON x.TALON_PED = p.TALON_PED AND x.NRO_PEDIDO = p.NRO_PEDIDO
CROSS APPLY (
    SELECT MAX(LTRIM(RTRIM(e.CLIENTE))) AS CLIENTE,
           SUM(CAST(ISNULL(e.CANT_PEDID, 0) AS FLOAT)) AS PED,
           SUM(CAST(ISNULL(e.CANT_PEND,  0) AS FLOAT)) AS PEND
    FROM dbo.BI_EFICIENCIA_LOGISTICA e
    WHERE e.TALON_PED = p.TALON_PED AND e.NRO_PEDIDO = p.NRO_PEDIDO
) e
GROUP BY p.TALON_PED, LTRIM(RTRIM(p.NRO_PEDIDO));

-- ── 1. Pedidos que no llegaron completos en la 1ª recepción ──────────
-- LECTURA:
--   GUIAS > 1 y PCT_A_HOY = 100%  → despachado por etapas
--   GUIAS = 1 y PCT_A_HOY < 100%  → faltante real
SELECT r.CANAL, r.TIPO, r.CLIENTE, r.NRO_PEDIDO,
       r.UNID_PEDIDAS,
       r.REC1                                                   AS FECHA_1RA_RECEPCION,
       u1.UNID                                                  AS UNID_1RA_RECEPCION,
       CAST(u1.UNID / NULLIF(r.UNID_PEDIDAS, 0) AS DECIMAL(6,4)) AS PCT_1RA,
       CAST(1.0 - r.UNID_PENDIENTES / NULLIF(r.UNID_PEDIDAS, 0) AS DECIMAL(6,4)) AS PCT_A_HOY,
       r.GUIAS
FROM #R r
CROSS APPLY (SELECT SUM(g.UNID) AS UNID FROM #G g
             WHERE g.TALON_PED = r.TALON_PED AND LTRIM(RTRIM(g.NRO_PEDIDO)) = r.NRO_PEDIDO
               AND g.FECHA_REC = r.REC1) u1
WHERE r.REC1 IS NOT NULL
  AND u1.UNID < r.UNID_PEDIDAS - 0.001
ORDER BY r.CANAL, r.TIPO, r.GUIAS DESC, PCT_1RA;

-- ── 2. Remitos de esos pedidos, uno por fila ─────────────────────────
-- Para ver cómo se fue despachando cada uno (fecha de remito vs guía).
SELECT g.CANAL, g.TIPO, LTRIM(RTRIM(g.NRO_PEDIDO)) AS NRO_PEDIDO, g.N_COMP,
       g.FECHA_REMITO, g.FECHA_REC AS FECHA_GUIA, g.SITUACION, g.UNID
FROM #G g
JOIN #R r ON r.TALON_PED = g.TALON_PED AND r.NRO_PEDIDO = LTRIM(RTRIM(g.NRO_PEDIDO))
WHERE r.GUIAS > 1 OR r.UNID_PENDIENTES > 0
ORDER BY g.CANAL, NRO_PEDIDO, g.FECHA_REC, g.N_COMP;

DROP TABLE #P; DROP TABLE #U; DROP TABLE #G; DROP TABLE #R;
