USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- diag_fill_rate_en_curso.sql
-- Fill Rate (02/12/2026): pedido 0000300099121 (UNFORGETTABLE, franquicia)
-- aparece PARCIAL 23,4% (15 de 64) en el remito R0080100026812 del 30/11,
-- pero logística dice que se terminó de remitir COMPLETO al día siguiente.
--
-- RO_SP_FILL_RATE mide el estado ACTUAL del pedido según
-- BI_EFICIENCIA_LOGISTICA. Hipótesis:
--   H1 (latencia)  BI_EFICIENCIA_LOGISTICA se carga de noche: los remitos
--                  de hoy no están, el pedido figura con saldo.
--   H2 (en curso)  Pedidos que se remiten en varios días: el último día
--                  cargado siempre los muestra a medio remitir.
--
-- Bloques:
--   1. El pedido del ejemplo: BI vs Tango en vivo
--   2. Últimos 30 días: PARCIAL abiertos (en curso) vs cerrados (faltante real)
--   3. ¿En cuántos días se remite un pedido? (para fijar un umbral)
-- ============================================================

DECLARE @PEDIDO VARCHAR(20) = '0000300099121';

-- ── 1a. Lo que ve BI ──────────────────────────────────────────────────
SELECT 'BI_EFICIENCIA_LOGISTICA' AS FUENTE,
       e.TALON_PED, LTRIM(RTRIM(e.NRO_PEDIDO)) AS NRO_PEDIDO,
       MAX(e.ESTADO_TANGO) AS ESTADO_TANGO,
       SUM(e.CANT_PEDID)   AS PEDIDAS,
       SUM(e.CANT_PEND)    AS PENDIENTES
FROM dbo.BI_EFICIENCIA_LOGISTICA e
WHERE LTRIM(RTRIM(e.NRO_PEDIDO)) = @PEDIDO
GROUP BY e.TALON_PED, LTRIM(RTRIM(e.NRO_PEDIDO));

-- ── 1b. Remitos del pedido que tiene BI, por día ──────────────────────
SELECT k.FECHA_COMP, k.N_COMP,
       SUM(CAST(f.CANTIDAD AS FLOAT)) AS UNID_REMITO
FROM (SELECT DISTINCT FECHA_COMP, N_COMP, COD_ARTICU
      FROM dbo.BI_KPI_LOG_FACTURACION
      WHERE LTRIM(RTRIM(NRO_PEDIDO)) = @PEDIDO) k
LEFT JOIN dbo.BI_FACTURACION_LOGISTICA f
  ON f.N_COMP = k.N_COMP AND f.COD_ARTICU = k.COD_ARTICU
GROUP BY k.FECHA_COMP, k.N_COMP
ORDER BY k.FECHA_COMP, k.N_COMP;

-- ── 1c. Hasta qué día están cargadas las tablas ───────────────────────
SELECT (SELECT MAX(FECHA_COMP) FROM dbo.BI_FACTURACION_LOGISTICA) AS MAX_FECHA_FACT_LOG,
       (SELECT MAX(FECHA_COMP) FROM dbo.BI_KPI_LOG_FACTURACION)   AS MAX_FECHA_KPI_LOG,
       (SELECT MAX(FECHA_PEDI) FROM dbo.BI_EFICIENCIA_LOGISTICA)  AS MAX_FECHA_PEDI_EFI;

-- ── 1d. Tango en vivo (cabecera + saldo por renglón) ──────────────────
-- GVA21.ESTADO: 2 Pendiente · 3 Cumplido · 4 Cerrado · 5 Anulado.
-- GVA03.CANT_PEN_D = pendiente de remitir (verificar nombre de columna).
DECLARE @Q NVARCHAR(MAX) = N'
    SELECT c.TALON_PED, LTRIM(RTRIM(c.NRO_PEDIDO)) AS NRO_PEDIDO, c.ESTADO,
           SUM(r.CANT_PEDID) AS PEDIDAS, SUM(r.CANT_PEN_D) AS PEND_REMITIR
    FROM LAKER_SA.dbo.GVA21 c
    JOIN LAKER_SA.dbo.GVA03 r ON r.TALON_PED = c.TALON_PED AND r.NRO_PEDIDO = c.NRO_PEDIDO
    WHERE LTRIM(RTRIM(c.NRO_PEDIDO)) = ''' + @PEDIDO + N'''
    GROUP BY c.TALON_PED, c.NRO_PEDIDO, c.ESTADO';
DECLARE @OQ NVARCHAR(MAX) = N'SELECT ''TANGO'' AS FUENTE, * FROM OPENQUERY([XL-TANGO], '''
                          + REPLACE(@Q, '''', '''''') + N''')';
EXEC sp_executesql @OQ;

-- ── 2. Últimos 30 días: qué hay detrás de los PARCIAL ─────────────────
-- Mismo universo que RO_SP_FILL_RATE (remitos del día → pedido → estado
-- actual), para todos los días a la vez. Un PARCIAL puede ser:
--   ABIERTO  (ESTADO_TANGO = PENDIENTE): Tango todavía espera remitirlo
--   CERRADO  (INCOMPLETO): se dio de baja el saldo → faltante real
-- FR_SIN_ABIERTOS = fill rate si los PARCIAL abiertos no contaran.
IF OBJECT_ID('tempdb..#PD') IS NOT NULL DROP TABLE #PD;
SELECT DISTINCT CAST(k.FECHA_COMP AS DATE) AS FECHA, k.TALON_PED, k.NRO_PEDIDO
INTO #PD
FROM dbo.BI_KPI_LOG_FACTURACION k
WHERE CAST(k.FECHA_COMP AS DATE) >= DATEADD(DAY, -30, CAST(GETDATE() AS DATE))
  AND k.NRO_PEDIDO IS NOT NULL;

IF OBJECT_ID('tempdb..#PE') IS NOT NULL DROP TABLE #PE;
SELECT e.TALON_PED, e.NRO_PEDIDO,
       MAX(ISNULL(e.ESTADO_TANGO, ''))      AS ESTADO_TANGO,
       SUM(CAST(ISNULL(e.CANT_PEDID, 0) AS FLOAT)) AS PED,
       SUM(CAST(ISNULL(e.CANT_PEND,  0) AS FLOAT)) AS PEND
INTO #PE
FROM dbo.BI_EFICIENCIA_LOGISTICA e
JOIN (SELECT DISTINCT TALON_PED, NRO_PEDIDO FROM #PD) p
  ON p.TALON_PED = e.TALON_PED AND p.NRO_PEDIDO = e.NRO_PEDIDO
GROUP BY e.TALON_PED, e.NRO_PEDIDO;

SELECT d.FECHA,
       COUNT(*)                                                         AS PEDIDOS,
       SUM(CASE WHEN p.PEND <= 0 THEN 1 ELSE 0 END)                     AS COMPLETOS,
       SUM(CASE WHEN p.PEND > 0 AND p.ESTADO_TANGO = 'PENDIENTE' THEN 1 ELSE 0 END) AS PARCIAL_ABIERTO,
       SUM(CASE WHEN p.PEND > 0 AND p.ESTADO_TANGO <> 'PENDIENTE' THEN 1 ELSE 0 END) AS PARCIAL_CERRADO,
       CAST(1.0 - SUM(p.PEND) / NULLIF(SUM(p.PED), 0) AS DECIMAL(6,4))  AS FILL_RATE_HOY,
       CAST(1.0 - SUM(CASE WHEN NOT (p.PEND > 0 AND p.ESTADO_TANGO = 'PENDIENTE') THEN p.PEND END)
                / NULLIF(SUM(CASE WHEN NOT (p.PEND > 0 AND p.ESTADO_TANGO = 'PENDIENTE') THEN p.PED END), 0)
            AS DECIMAL(6,4))                                            AS FR_SIN_ABIERTOS
FROM #PD d
JOIN #PE p ON p.TALON_PED = d.TALON_PED AND p.NRO_PEDIDO = d.NRO_PEDIDO
GROUP BY d.FECHA
ORDER BY d.FECHA DESC;

-- ── 3. ¿En cuántos días se remite un pedido? ──────────────────────────
-- Pedidos con remitos en los últimos 90 días: días corridos entre el
-- primer y el último remito. Si casi todos terminan en 0–2 días, ese es
-- el umbral para considerar un pedido abierto como "en curso".
;WITH R AS (
    SELECT k.TALON_PED, k.NRO_PEDIDO,
           MIN(CAST(k.FECHA_COMP AS DATE)) AS PRIMER_REMITO,
           MAX(CAST(k.FECHA_COMP AS DATE)) AS ULTIMO_REMITO,
           COUNT(DISTINCT k.FECHA_COMP)    AS DIAS_CON_REMITO
    FROM dbo.BI_KPI_LOG_FACTURACION k
    WHERE CAST(k.FECHA_COMP AS DATE) >= DATEADD(DAY, -90, CAST(GETDATE() AS DATE))
      AND k.NRO_PEDIDO IS NOT NULL
    GROUP BY k.TALON_PED, k.NRO_PEDIDO
)
SELECT CASE WHEN DATEDIFF(DAY, PRIMER_REMITO, ULTIMO_REMITO) >= 10 THEN '10+'
            ELSE CAST(DATEDIFF(DAY, PRIMER_REMITO, ULTIMO_REMITO) AS VARCHAR(3)) END AS DIAS_ENTRE_1ER_Y_ULT_REMITO,
       COUNT(*)                                                   AS PEDIDOS,
       CAST(COUNT(*) * 1.0 / SUM(COUNT(*)) OVER () AS DECIMAL(6,4)) AS PCT
FROM R
GROUP BY CASE WHEN DATEDIFF(DAY, PRIMER_REMITO, ULTIMO_REMITO) >= 10 THEN '10+'
              ELSE CAST(DATEDIFF(DAY, PRIMER_REMITO, ULTIMO_REMITO) AS VARCHAR(3)) END
ORDER BY MIN(DATEDIFF(DAY, PRIMER_REMITO, ULTIMO_REMITO));

DROP TABLE #PD; DROP TABLE #PE;
