USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- diag_fill_rate_guia.sql
-- Fill Rate (02/12/2026): logística propone que el disparador para evaluar
-- un pedido (100% o parcial) sea la GUÍA DE DESPACHO: para locales propios
-- y franquicias la guía se genera siempre, cuando el pedido se despacha.
-- Mientras no hay guía, el pedido está EN CURSO.
--
-- Supuestos a verificar antes de tocar RO_SP_FILL_RATE:
--   1. Cobertura: los remitos de propios/franquicias tienen fila en
--      RO_T_DESPACHO_PEDIDOS (por N_COMP) y, una vez despachados, FECHA_GUIA.
--   2. Frescura: RO_T_DESPACHO_PEDIDOS se actualiza durante el día.
--   3. Una guía por pedido: un pedido remitido en varios días, ¿sale con
--      una sola guía o con una por remito?
--   4. Demora remito → guía (cuánto queda un pedido "en curso").
--   5. Mayoristas / Dist. Inicial: ¿tienen guía? (define si la regla aplica).
-- ============================================================

DECLARE @PEDIDO VARCHAR(20) = '0000300099121';
DECLARE @DESDE  DATE = DATEADD(DAY, -30, CAST(GETDATE() AS DATE));

-- ── 0. El pedido del ejemplo: sus remitos y sus guías ─────────────────
SELECT LTRIM(RTRIM(d.NRO_PEDIDO)) AS NRO_PEDIDO, d.N_COMP, d.ESTADO_DESPACHO,
       d.PROX_DESPACHO, d.FECHA_GUIA, d.CANAL, d.CLIENTE
FROM dbo.RO_T_DESPACHO_PEDIDOS d
WHERE LTRIM(RTRIM(d.NRO_PEDIDO)) = @PEDIDO
ORDER BY d.N_COMP;

-- ── Universo: remitos de los últimos 30 días con su pedido y su guía ──
IF OBJECT_ID('tempdb..#RG') IS NOT NULL DROP TABLE #RG;
SELECT
    r.N_COMP, r.FECHA_REMITO, r.TALON_PED, r.NRO_PEDIDO, r.CANAL, r.TIPO_FACTURACION,
    g.TIENE_FILA, g.FECHA_GUIA, g.ESTADO_DESPACHO
INTO #RG
FROM (
    SELECT LTRIM(RTRIM(k.N_COMP)) COLLATE DATABASE_DEFAULT      AS N_COMP,
           MIN(CAST(k.FECHA_COMP AS DATE))                     AS FECHA_REMITO,
           k.TALON_PED,
           LTRIM(RTRIM(k.NRO_PEDIDO)) COLLATE DATABASE_DEFAULT AS NRO_PEDIDO,
           MAX(f.CANAL)            AS CANAL,
           MAX(f.TIPO_FACTURACION) AS TIPO_FACTURACION
    FROM dbo.BI_KPI_LOG_FACTURACION k
    LEFT JOIN dbo.BI_FACTURACION_LOGISTICA f
      ON f.N_COMP = k.N_COMP AND f.COD_ARTICU = k.COD_ARTICU
    WHERE CAST(k.FECHA_COMP AS DATE) >= @DESDE
      AND k.NRO_PEDIDO IS NOT NULL
    GROUP BY LTRIM(RTRIM(k.N_COMP)), k.TALON_PED, LTRIM(RTRIM(k.NRO_PEDIDO))
) r
OUTER APPLY (
    SELECT 1 AS TIENE_FILA,
           MIN(d.FECHA_GUIA)      AS FECHA_GUIA,
           MAX(d.ESTADO_DESPACHO) AS ESTADO_DESPACHO
    FROM dbo.RO_T_DESPACHO_PEDIDOS d
    WHERE LTRIM(RTRIM(d.N_COMP)) COLLATE DATABASE_DEFAULT = r.N_COMP
    HAVING COUNT(*) > 0
) g;

-- ── 1. Cobertura por canal y tipo ─────────────────────────────────────
-- Para que la regla funcione, en PROPIOS/FRANQUICIAS SIN_FILA debería ser
-- ~0 y CON_GUIA casi todo (salvo lo de hoy/ayer, que puede no haber salido).
SELECT ISNULL(CANAL, '(sin canal)') AS CANAL, ISNULL(TIPO_FACTURACION, '(NULL)') AS TIPO,
       COUNT(*)                                                       AS REMITOS,
       SUM(CASE WHEN TIENE_FILA IS NULL THEN 1 ELSE 0 END)            AS SIN_FILA_DESPACHO,
       SUM(CASE WHEN FECHA_GUIA IS NOT NULL THEN 1 ELSE 0 END)        AS CON_GUIA,
       SUM(CASE WHEN TIENE_FILA = 1 AND FECHA_GUIA IS NULL THEN 1 ELSE 0 END) AS SIN_GUIA_TODAVIA
FROM #RG
GROUP BY ISNULL(CANAL, '(sin canal)'), ISNULL(TIPO_FACTURACION, '(NULL)')
ORDER BY CANAL, TIPO;

-- ── 2. Frescura de la tabla de despacho ───────────────────────────────
SELECT MAX(FECHA_GUIA) AS MAX_FECHA_GUIA,
       SUM(CASE WHEN CAST(FECHA_GUIA AS DATE) = CAST(GETDATE() AS DATE) THEN 1 ELSE 0 END) AS FILAS_CON_GUIA_HOY
FROM dbo.RO_T_DESPACHO_PEDIDOS;

-- ── 3. Pedidos con varios remitos: ¿una guía o varias? ────────────────
-- MISMA_GUIA = todos sus remitos salieron con la misma fecha de guía.
-- Si predominan GUIAS_DISTINTAS, el pedido se despacha por partes y la
-- regla tiene que esperar la ÚLTIMA guía (o medir cada despacho).
;WITH P AS (
    SELECT CANAL, TALON_PED, NRO_PEDIDO,
           COUNT(DISTINCT N_COMP)                     AS REMITOS,
           COUNT(DISTINCT FECHA_REMITO)               AS DIAS_REMITO,
           COUNT(DISTINCT CAST(FECHA_GUIA AS DATE))   AS FECHAS_GUIA,
           SUM(CASE WHEN FECHA_GUIA IS NULL THEN 1 ELSE 0 END) AS REMITOS_SIN_GUIA
    FROM #RG
    WHERE CANAL IN ('LOCALES PROPIOS', 'FRANQUICIAS')
    GROUP BY CANAL, TALON_PED, NRO_PEDIDO
    HAVING COUNT(DISTINCT FECHA_REMITO) > 1
)
SELECT CANAL,
       COUNT(*)                                                   AS PEDIDOS_VARIOS_DIAS,
       SUM(CASE WHEN FECHAS_GUIA = 1 AND REMITOS_SIN_GUIA = 0 THEN 1 ELSE 0 END) AS MISMA_GUIA,
       SUM(CASE WHEN FECHAS_GUIA > 1 THEN 1 ELSE 0 END)           AS GUIAS_DISTINTAS,
       SUM(CASE WHEN REMITOS_SIN_GUIA > 0 THEN 1 ELSE 0 END)      AS ALGUN_REMITO_SIN_GUIA
FROM P
GROUP BY CANAL;

-- ── 4. Días entre el remito y la guía (propios y franquicias) ─────────
SELECT CANAL,
       CASE WHEN DATEDIFF(DAY, FECHA_REMITO, CAST(FECHA_GUIA AS DATE)) >= 7 THEN '7+'
            ELSE CAST(DATEDIFF(DAY, FECHA_REMITO, CAST(FECHA_GUIA AS DATE)) AS VARCHAR(3)) END AS DIAS_REMITO_A_GUIA,
       COUNT(*) AS REMITOS
FROM #RG
WHERE FECHA_GUIA IS NOT NULL AND CANAL IN ('LOCALES PROPIOS', 'FRANQUICIAS')
GROUP BY CANAL,
         CASE WHEN DATEDIFF(DAY, FECHA_REMITO, CAST(FECHA_GUIA AS DATE)) >= 7 THEN '7+'
              ELSE CAST(DATEDIFF(DAY, FECHA_REMITO, CAST(FECHA_GUIA AS DATE)) AS VARCHAR(3)) END
ORDER BY CANAL, MIN(DATEDIFF(DAY, FECHA_REMITO, CAST(FECHA_GUIA AS DATE)));

-- ── 5. Remitos sin guía de más de 3 días (propios y franquicias) ──────
-- Si hay muchos, un pedido podría quedar EN CURSO para siempre: hace falta
-- un tope (ej. sin guía a los N días → se evalúa igual).
SELECT TOP 30 CANAL, NRO_PEDIDO, N_COMP, FECHA_REMITO, ESTADO_DESPACHO,
       DATEDIFF(DAY, FECHA_REMITO, CAST(GETDATE() AS DATE)) AS DIAS_SIN_GUIA
FROM #RG
WHERE FECHA_GUIA IS NULL AND CANAL IN ('LOCALES PROPIOS', 'FRANQUICIAS')
  AND FECHA_REMITO <= DATEADD(DAY, -3, CAST(GETDATE() AS DATE))
ORDER BY FECHA_REMITO;

DROP TABLE #RG;
