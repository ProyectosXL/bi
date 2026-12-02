USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- diag_despacho_no_pickeables.sql
-- Logística (02/12/2026): Uniformes Dama, Gráficas y Tarjetones "no se
-- pickean en el equipo" y eso afecta los indicadores de la pestaña
-- DESPACHO del tablero BI.
--
-- Despacho mide COMPROBANTES (remitos), no artículos:
--   EN TERMINO si FECHA_GUIA <= PROX_DESPACHO (RO_SP_DESPACHO).
-- Hipótesis: estos ítems salen en un remito aparte (o se agregan a un
-- remito) que no pasa por el circuito normal de picking/guía, y ese
-- comprobante queda FUERA DE PLAZO aunque la mercadería del pedido haya
-- salido a tiempo.
--
-- Cruce remito → artículos: BI_FACTURACION_LOGISTICA (N_COMP + COD_ARTICU),
-- misma fuente que RO_SP_FILL_RATE.
-- Usa ESTADO_DESPACHO tal como viene de la tabla (sin el ajuste de corte
-- de 12 hs / feriados del SP): alcanza para comparar, el ajuste solo
-- puede pasar FUERA DE PLAZO → EN TERMINO.
--
-- Artículos (confirmados en Tango el 02/12/2026):
--   Uniformes Dama XPAKUF-001 · Gráficas XPAKGR-*, SPAKGR-* ·
--   Tarjetones XPAKTJ-010, XPAKVS-015/021/029, XP-PA-TDI, SP-PA-TDI
-- ============================================================

-- RO_T_DESPACHO_PEDIDOS tiene datos desde el 28/10/2026.
DECLARE @DESDE DATE = '2026-10-29';
DECLARE @HASTA DATE = '2026-12-01';

IF OBJECT_ID('tempdb..#ART') IS NOT NULL DROP TABLE #ART;
CREATE TABLE #ART (PATRON NVARCHAR(50), GRUPO NVARCHAR(30));
INSERT INTO #ART VALUES
    (N'XPAKUF-001%', N'UNIFORMES DAMA'),
    (N'XPAKGR-%',    N'GRAFICAS'),
    (N'SPAKGR-%',    N'GRAFICAS'),
    (N'XPAKTJ-010%', N'TARJETONES'),
    (N'XPAKVS-015%', N'TARJETONES'),
    (N'XPAKVS-021%', N'TARJETONES'),
    (N'XPAKVS-029%', N'TARJETONES'),
    (N'XP-PA-TDI%',  N'TARJETONES'),
    (N'SP-PA-TDI%',  N'TARJETONES');

-- ── Comprobantes despachados del período (una fila por N_COMP) ───────
IF OBJECT_ID('tempdb..#C') IS NOT NULL DROP TABLE #C;
SELECT
    LTRIM(RTRIM(d.N_COMP)) COLLATE DATABASE_DEFAULT AS N_COMP,
    MAX(d.CANAL)                         AS CANAL,
    MAX(d.CLIENTE)                       AS CLIENTE,
    MIN(LTRIM(RTRIM(d.NRO_PEDIDO)))      AS NRO_PEDIDO,
    COUNT(DISTINCT d.NRO_PEDIDO)         AS PEDIDOS,
    MIN(d.FECHA_GUIA)                    AS FECHA_GUIA,
    MIN(d.PROX_DESPACHO)                 AS PROX_DESPACHO,
    CASE WHEN MAX(CASE WHEN d.ESTADO_DESPACHO = 'FUERA DE PLAZO' THEN 1 ELSE 0 END) = 1
         THEN 'FUERA DE PLAZO' ELSE 'EN TERMINO' END AS ESTADO,
    MIN(DATEDIFF(DAY, d.FECHA_GUIA, d.PROX_DESPACHO)) AS DESVIO
INTO #C
FROM dbo.RO_T_DESPACHO_PEDIDOS d
WHERE d.ESTADO_DESPACHO IN ('EN TERMINO', 'FUERA DE PLAZO')
  AND d.FECHA_GUIA >= @DESDE AND d.FECHA_GUIA < DATEADD(DAY, 1, @HASTA)
GROUP BY LTRIM(RTRIM(d.N_COMP));

-- ── Artículos de esos comprobantes ───────────────────────────────────
IF OBJECT_ID('tempdb..#A') IS NOT NULL DROP TABLE #A;
SELECT
    LTRIM(RTRIM(f.N_COMP)) COLLATE DATABASE_DEFAULT AS N_COMP,
    LTRIM(RTRIM(f.COD_ARTICU))                       AS COD_ARTICU,
    MIN(f.FECHA_COMP)                                AS FECHA_COMP,
    SUM(CAST(f.CANTIDAD AS FLOAT))                   AS CANTIDAD,
    MAX(a.GRUPO)                                     AS GRUPO
INTO #A
FROM dbo.BI_FACTURACION_LOGISTICA f
OUTER APPLY (
    SELECT TOP 1 x.GRUPO FROM #ART x
    WHERE f.COD_ARTICU COLLATE Modern_Spanish_CI_AI LIKE x.PATRON COLLATE Modern_Spanish_CI_AI
) a
WHERE f.FECHA_COMP >= DATEADD(DAY, -60, @DESDE)
  AND LTRIM(RTRIM(f.N_COMP)) COLLATE DATABASE_DEFAULT IN (SELECT N_COMP FROM #C)
GROUP BY LTRIM(RTRIM(f.N_COMP)), LTRIM(RTRIM(f.COD_ARTICU));

-- ── Clase de cada comprobante ────────────────────────────────────────
--   SOLO NO PICK = todo el remito son estos ítems
--   MIXTO        = trae estos ítems y mercadería
--   NORMAL       = no trae ninguno
--   SIN ARTICULOS= no cruzó con BI_FACTURACION_LOGISTICA
IF OBJECT_ID('tempdb..#K') IS NOT NULL DROP TABLE #K;
SELECT c.*,
       CASE WHEN x.RENGLONES IS NULL      THEN 'SIN ARTICULOS'
            WHEN x.RENG_NP = x.RENGLONES  THEN 'SOLO NO PICK'
            WHEN x.RENG_NP > 0            THEN 'MIXTO'
            ELSE 'NORMAL' END             AS CLASE,
       x.GRUPOS, x.UNID, x.UNID_NP, x.FECHA_COMP
INTO #K
FROM #C c
LEFT JOIN (
    SELECT N_COMP,
           COUNT(*)                                          AS RENGLONES,
           SUM(CASE WHEN GRUPO IS NOT NULL THEN 1 ELSE 0 END) AS RENG_NP,
           SUM(CANTIDAD)                                     AS UNID,
           SUM(CASE WHEN GRUPO IS NOT NULL THEN CANTIDAD ELSE 0 END) AS UNID_NP,
           MIN(FECHA_COMP)                                   AS FECHA_COMP,
           STUFF((SELECT DISTINCT ', ' + a2.GRUPO FROM #A a2
                  WHERE a2.N_COMP = a.N_COMP AND a2.GRUPO IS NOT NULL
                  FOR XML PATH('')), 1, 2, '')               AS GRUPOS
    FROM #A a
    GROUP BY N_COMP
) x ON x.N_COMP = c.N_COMP;

-- ── 1. Eficacia por clase de comprobante ─────────────────────────────
-- Si SOLO NO PICK (o MIXTO) tiene eficacia mucho más baja que NORMAL,
-- se confirma lo de logística. Revisar que SIN ARTICULOS sea chico.
SELECT CLASE,
       COUNT(*)                                                     AS COMPROBANTES,
       SUM(CASE WHEN ESTADO = 'FUERA DE PLAZO' THEN 1 ELSE 0 END)   AS FUERA_PLAZO,
       CAST(AVG(CASE WHEN ESTADO = 'EN TERMINO' THEN 1.0 ELSE 0 END) AS DECIMAL(6,4)) AS EFICACIA,
       AVG(CAST(DESVIO AS FLOAT))                                   AS DESVIO_PROM
FROM #K
GROUP BY CLASE
ORDER BY CLASE;

-- ── 1b. Lo mismo por canal ───────────────────────────────────────────
SELECT CANAL, CLASE,
       COUNT(*)                                                     AS COMPROBANTES,
       SUM(CASE WHEN ESTADO = 'FUERA DE PLAZO' THEN 1 ELSE 0 END)   AS FUERA_PLAZO,
       CAST(AVG(CASE WHEN ESTADO = 'EN TERMINO' THEN 1.0 ELSE 0 END) AS DECIMAL(6,4)) AS EFICACIA
FROM #K
GROUP BY CANAL, CLASE
ORDER BY CANAL, CLASE;

-- ── 2. Eficacia del tablero hoy vs sacando los SOLO NO PICK ──────────
SELECT
    CAST(AVG(CASE WHEN ESTADO = 'EN TERMINO' THEN 1.0 ELSE 0 END) AS DECIMAL(6,4)) AS EFICACIA_ACTUAL,
    COUNT(*)                                                                       AS COMP_ACTUAL,
    CAST(AVG(CASE WHEN CLASE <> 'SOLO NO PICK'
                  THEN CASE WHEN ESTADO = 'EN TERMINO' THEN 1.0 ELSE 0 END END) AS DECIMAL(6,4)) AS EFICACIA_SIN_SOLO_NP,
    SUM(CASE WHEN CLASE <> 'SOLO NO PICK' THEN 1 ELSE 0 END)                       AS COMP_SIN_SOLO_NP,
    SUM(CASE WHEN CLASE = 'SOLO NO PICK' AND ESTADO = 'FUERA DE PLAZO' THEN 1 ELSE 0 END) AS FUERA_PLAZO_SOLO_NP
FROM #K;

-- ── 3. ¿El pedido salió a tiempo en otro remito? ─────────────────────
-- Para los SOLO NO PICK fuera de plazo: si el mismo pedido tiene otro
-- comprobante EN TERMINO, la mercadería salió bien y solo se atrasó el
-- remito de gráficas/tarjetones/uniformes.
-- (el EXISTS va en un OUTER APPLY: SQL Server no acepta un SUM sobre
--  una subconsulta)
SELECT
    k.CLASE,
    COUNT(*)                     AS COMP_FUERA_PLAZO,
    SUM(ISNULL(o.HAY, 0))        AS PEDIDO_SALIO_EN_TERMINO_EN_OTRO_REMITO
FROM #K k
OUTER APPLY (
    SELECT TOP 1 1 AS HAY
    FROM dbo.RO_T_DESPACHO_PEDIDOS d2
    WHERE LTRIM(RTRIM(d2.NRO_PEDIDO)) = k.NRO_PEDIDO
      AND LTRIM(RTRIM(d2.N_COMP)) COLLATE DATABASE_DEFAULT <> k.N_COMP
      AND d2.ESTADO_DESPACHO = 'EN TERMINO'
) o
WHERE k.ESTADO = 'FUERA DE PLAZO' AND k.CLASE IN ('SOLO NO PICK', 'MIXTO')
GROUP BY k.CLASE;

-- ── 4. Muestra: comprobantes SOLO NO PICK / MIXTO fuera de plazo ─────
-- FECHA_COMP = fecha del remito; si es muy posterior a PROX_DESPACHO,
-- el remito se hizo tarde (no es un problema de la guía).
SELECT TOP 50
    CLASE, CANAL, CLIENTE, NRO_PEDIDO, N_COMP, GRUPOS,
    UNID_NP, UNID,
    CAST(PROX_DESPACHO AS DATE) AS PROX_DESPACHO,
    CAST(FECHA_COMP    AS DATE) AS FECHA_REMITO,
    CAST(FECHA_GUIA    AS DATE) AS FECHA_GUIA,
    DESVIO
FROM #K
WHERE ESTADO = 'FUERA DE PLAZO' AND CLASE IN ('SOLO NO PICK', 'MIXTO')
ORDER BY CLASE DESC, DESVIO;

DROP TABLE #K; DROP TABLE #A; DROP TABLE #C; DROP TABLE #ART;
