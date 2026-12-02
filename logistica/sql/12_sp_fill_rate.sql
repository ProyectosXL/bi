USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- 12_sp_fill_rate.sql
-- RO_SP_FILL_RATE
-- Fill Rate por remito: qué se remitió en un día, a qué pedido
-- corresponde cada remito y cómo quedó el cumplimiento del pedido.
--
-- Fuentes:
--   BI_FACTURACION_LOGISTICA  cantidad REAL por remito + artículo
--                             (no tiene nro. de pedido)
--   BI_KPI_LOG_FACTURACION    solo como MAPA remito + artículo → pedido.
--                             OJO: su CANT_FACTURADA repite el total del
--                             pedido en cada remito; no sumarla.
--   BI_EFICIENCIA_LOGISTICA   estado ACTUAL del pedido (pedidas/pendientes)
--   [XL-TANGO] STA14/STA20    cantidad de kits por remito (apertura)
--
--   RO_T_DESPACHO_PEDIDOS     guía de despacho de cada remito (FECHA_GUIA)
--
-- Si un artículo del remito figura en más de un pedido (≈0,5% de los
-- casos), sus unidades se reparten en proporción a lo pedido.
--
-- PRIMERA RECEPCIÓN (02/12/2026, definido con logística):
--   El fill rate de un pedido es lo que el local recibió en el PRIMER
--   despacho, y queda fijo: lo que se remita después completa el pedido
--   para el local, pero NO mejora el indicador.
--     Fecha de recepción de un remito = fecha de su guía de despacho.
--       · Remito sin fila en RO_T_DESPACHO_PEDIDOS (ecommerce, hueco de la
--         tabla, ~2–3% en propios/franquicias): se toma la fecha del remito,
--         salvo que el pedido tenga otros remitos con guía: entonces se
--         asume que viajó con la primera guía posterior a su fecha.
--       · Remito con fila pero todavía sin guía: no recibido.
--     Primera recepción = la fecha de recepción más temprana del pedido.
--     % cumplido = unidades de los remitos de esa fecha ÷ unidades pedidas.
--   Estados del pedido:
--     EN CURSO = ningún remito recibido todavía (todos esperan guía), y el
--                más viejo lleva <= @TOPE_SIN_GUIA días hábiles sin guía.
--                No entra en el fill rate ni en pedidos completos.
--     COMPLETO / PARCIAL = según la primera recepción.
--     Sin guía pasado el tope: se evalúa con lo remitido a hoy (criterio
--       anterior), para que un pedido demorado no desaparezca del KPI.
--   Seguimiento (logística quiere ver si se preparan por etapas a
--   propósito): GUIAS = cantidad de despachos (fechas de recepción) del
--   pedido; RS1 trae PED_VARIAS_GUIAS y FILL_RATE_A_HOY (criterio anterior,
--   lo remitido a hoy) para comparar.
--   Control: UNID_REMITOS_TOTAL (suma de todos los remitos del pedido)
--   debería coincidir con UNID_REMITIDAS_ACUM (pedidas − pendientes);
--   PED_DIF_CONTROL cuenta los que no (p. ej. kits).
-- ============================================================

IF OBJECT_ID('dbo.RO_SP_FILL_RATE','P') IS NOT NULL
    DROP PROCEDURE dbo.RO_SP_FILL_RATE;
GO

CREATE PROCEDURE dbo.RO_SP_FILL_RATE
    @FECHA DATE          = NULL,   -- NULL = último día con remitos cargados
    @CANAL NVARCHAR(100) = NULL,   -- NULL = todos
    @TIPO  NVARCHAR(50)  = NULL    -- NULL = todos (REPOSICION / DIST. INICIAL)
AS
BEGIN
    SET NOCOUNT ON;

    -- Días hábiles que un pedido puede esperar la guía antes de evaluarse igual
    DECLARE @TOPE_SIN_GUIA INT = 5;
    DECLARE @HOY DATE = CAST(GETDATE() AS DATE);

    DECLARE @FECHA_MAX DATE = (SELECT MAX(FECHA_COMP) FROM dbo.BI_FACTURACION_LOGISTICA);
    IF @FECHA IS NULL SET @FECHA = @FECHA_MAX;
    DECLARE @FECHA_TXT VARCHAR(10) = CONVERT(VARCHAR(10), @FECHA, 23);

    -- ── 1. Remitos del día (cantidad real por remito + artículo) ──────────
    SELECT f.N_COMP, f.COD_ARTICU,
           CAST(f.CANTIDAD AS FLOAT)            AS CANTIDAD,
           LTRIM(RTRIM(f.CLIENTE))              AS CLIENTE,
           f.CANAL,
           ISNULL(f.TIPO_FACTURACION, '(NULL)') AS TIPO_FACTURACION
    INTO #R
    FROM dbo.BI_FACTURACION_LOGISTICA f
    WHERE f.FECHA_COMP = @FECHA
      AND (@CANAL IS NULL OR f.CANAL = @CANAL)
      AND (@TIPO  IS NULL OR f.TIPO_FACTURACION = @TIPO);

    CREATE NONCLUSTERED INDEX IX_R ON #R (N_COMP, COD_ARTICU);

    -- ── 1b. Kits por remito (Tango, vía linked server XL-TANGO) ──────────
    -- BI_FACTURACION_LOGISTICA solo trae los componentes. En STA20 cada kit
    -- tiene un renglón cabecera (COD_ARTICU = COD_ARTICU_KIT, CANTIDAD = kits)
    -- y debajo sus componentes (COD_ARTICU_KIT = código del kit).
    -- OPENQUERY (no INSERT…EXEC AT) para no abrir transacción distribuida.
    -- Si Tango no responde, el resto del SP sigue y los kits quedan en NULL.
    CREATE TABLE #K (N_COMP VARCHAR(20) COLLATE DATABASE_DEFAULT, KITS FLOAT, UNID_KIT FLOAT);
    DECLARE @KITS_OK BIT = 1;
    DECLARE @LISTA NVARCHAR(MAX) = STUFF((
        SELECT DISTINCT N''',''' + CAST(N_COMP AS NVARCHAR(20)) COLLATE DATABASE_DEFAULT
        FROM #R WHERE CHARINDEX('''', N_COMP) = 0 FOR XML PATH(''), TYPE
    ).value('.', 'NVARCHAR(MAX)'), 1, 3, N'');
    IF @LISTA IS NOT NULL
    BEGIN
        DECLARE @QK NVARCHAR(MAX) = N'SELECT h.N_COMP,
                SUM(CASE WHEN r.COD_ARTICU =  r.COD_ARTICU_KIT THEN r.CANTIDAD ELSE 0 END) AS KITS,
                SUM(CASE WHEN r.COD_ARTICU <> r.COD_ARTICU_KIT THEN r.CANTIDAD ELSE 0 END) AS UNID_KIT
            FROM LAKER_SA.dbo.STA14 h
            JOIN LAKER_SA.dbo.STA20 r ON r.TCOMP_IN_S = h.TCOMP_IN_S AND r.NCOMP_IN_S = h.NCOMP_IN_S
            WHERE h.T_COMP = ''REM'' AND h.N_COMP IN (''' + @LISTA + N''')
              AND ISNULL(r.COD_ARTICU_KIT, '''') <> ''''
            GROUP BY h.N_COMP';
        DECLARE @OQ NVARCHAR(MAX) = N'INSERT INTO #K SELECT * FROM OPENQUERY([XL-TANGO], '''
                                  + REPLACE(@QK, '''', '''''') + N''')';
        BEGIN TRY
            EXEC sp_executesql @OQ;
        END TRY
        BEGIN CATCH
            TRUNCATE TABLE #K;
            SET @KITS_OK = 0;
        END CATCH
    END;

    -- ── 2. Mapa remito + artículo → pedido, con peso de reparto ───────────
    SELECT k.N_COMP, k.COD_ARTICU, k.TALON_PED, k.NRO_PEDIDO,
           MAX(ISNULL(k.CANT_PEDID, 0)) AS CANT_PEDID
    INTO #M
    FROM dbo.BI_KPI_LOG_FACTURACION k
    WHERE k.FECHA_COMP = @FECHA_TXT
      AND k.N_COMP IN (SELECT N_COMP FROM #R)
    GROUP BY k.N_COMP, k.COD_ARTICU, k.TALON_PED, k.NRO_PEDIDO;

    ALTER TABLE #M ADD PESO FLOAT;

    ;WITH T AS (
        SELECT N_COMP, COD_ARTICU, SUM(CANT_PEDID) AS TOT, COUNT(*) AS N
        FROM #M GROUP BY N_COMP, COD_ARTICU
    )
    UPDATE m SET PESO = CASE WHEN t.TOT > 0 THEN m.CANT_PEDID / t.TOT ELSE 1.0 / t.N END
    FROM #M m JOIN T t ON t.N_COMP = m.N_COMP AND t.COD_ARTICU = m.COD_ARTICU;

    -- ── 3. Unidades por remito × pedido (pedido NULL = sin pedido asociado)
    SELECT r.N_COMP, m.TALON_PED, m.NRO_PEDIDO,
           MAX(r.CLIENTE)          AS CLIENTE_REMITO,
           MAX(r.CANAL)            AS CANAL,
           MAX(r.TIPO_FACTURACION) AS TIPO_FACTURACION,
           SUM(r.CANTIDAD * ISNULL(m.PESO, 1.0)) AS UNID_REMITO
    INTO #RP
    FROM #R r
    LEFT JOIN #M m ON m.N_COMP = r.N_COMP AND m.COD_ARTICU = r.COD_ARTICU
    GROUP BY r.N_COMP, m.TALON_PED, m.NRO_PEDIDO;

    -- ── 4. Estado actual de los pedidos atendidos ─────────────────────────
    SELECT e.TALON_PED, e.NRO_PEDIDO,
           MIN(e.FECHA_PEDI)                 AS FECHA_PEDI,
           MAX(LTRIM(RTRIM(e.CLIENTE)))      AS CLIENTE,
           MAX(ISNULL(e.ESTADO_TANGO, ''))   AS ESTADO_TANGO,
           SUM(CAST(ISNULL(e.CANT_PEDID, 0) AS FLOAT)) AS UNID_PEDIDAS,
           SUM(CAST(ISNULL(e.CANT_PEND,  0) AS FLOAT)) AS UNID_PENDIENTES
    INTO #PED
    FROM dbo.BI_EFICIENCIA_LOGISTICA e
    JOIN (SELECT DISTINCT TALON_PED, NRO_PEDIDO FROM #RP WHERE NRO_PEDIDO IS NOT NULL) p
      ON p.NRO_PEDIDO = e.NRO_PEDIDO AND p.TALON_PED = e.TALON_PED
    GROUP BY e.TALON_PED, e.NRO_PEDIDO;

    CREATE CLUSTERED INDEX IX_PED ON #PED (NRO_PEDIDO, TALON_PED);

    -- ── 5. Todos los remitos de esos pedidos (cualquier fecha) ────────────
    -- Mismo reparto por peso que el paso 2, pero sobre todos los remitos del
    -- pedido: hace falta saber qué llegó en el primer despacho.
    SELECT DISTINCT k.N_COMP
    INTO #RN
    FROM dbo.BI_KPI_LOG_FACTURACION k
    JOIN #PED p ON p.NRO_PEDIDO = k.NRO_PEDIDO AND p.TALON_PED = k.TALON_PED;

    SELECT k.N_COMP, k.COD_ARTICU, k.TALON_PED, k.NRO_PEDIDO,
           MAX(ISNULL(k.CANT_PEDID, 0)) AS CANT_PEDID
    INTO #MA
    FROM dbo.BI_KPI_LOG_FACTURACION k
    WHERE k.N_COMP IN (SELECT N_COMP FROM #RN)
    GROUP BY k.N_COMP, k.COD_ARTICU, k.TALON_PED, k.NRO_PEDIDO;

    ALTER TABLE #MA ADD PESO FLOAT;

    ;WITH T AS (
        SELECT N_COMP, COD_ARTICU, SUM(CANT_PEDID) AS TOT, COUNT(*) AS N
        FROM #MA GROUP BY N_COMP, COD_ARTICU
    )
    UPDATE m SET PESO = CASE WHEN t.TOT > 0 THEN m.CANT_PEDID / t.TOT ELSE 1.0 / t.N END
    FROM #MA m JOIN T t ON t.N_COMP = m.N_COMP AND t.COD_ARTICU = m.COD_ARTICU;

    -- Unidades por remito × pedido (solo los pedidos de #PED)
    SELECT LTRIM(RTRIM(m.N_COMP)) COLLATE DATABASE_DEFAULT AS N_COMP,
           m.TALON_PED, m.NRO_PEDIDO,
           MIN(CAST(f.FECHA_COMP AS DATE))       AS FECHA_REMITO,
           SUM(CAST(f.CANTIDAD AS FLOAT) * m.PESO) AS UNID
    INTO #RU
    FROM #MA m
    JOIN #PED p ON p.NRO_PEDIDO = m.NRO_PEDIDO AND p.TALON_PED = m.TALON_PED
    JOIN dbo.BI_FACTURACION_LOGISTICA f ON f.N_COMP = m.N_COMP AND f.COD_ARTICU = m.COD_ARTICU
    GROUP BY LTRIM(RTRIM(m.N_COMP)), m.TALON_PED, m.NRO_PEDIDO;

    -- ── 6. Guía de despacho de cada remito ────────────────────────────────
    -- Por pedido (índice NRO_PEDIDO). Remito en #DG = tiene fila en la tabla
    -- de despacho; con FECHA_GUIA NULL = todavía no salió.
    SELECT LTRIM(RTRIM(d.N_COMP)) COLLATE DATABASE_DEFAULT AS N_COMP,
           MIN(CAST(d.FECHA_GUIA AS DATE))                 AS FECHA_GUIA
    INTO #DG
    FROM dbo.RO_T_DESPACHO_PEDIDOS d
    JOIN #PED p ON p.NRO_PEDIDO = d.NRO_PEDIDO AND p.TALON_PED = d.TALON_PED
    GROUP BY LTRIM(RTRIM(d.N_COMP));

    -- Fecha de recepción de cada remito (ver encabezado)
    SELECT ru.*,
           CASE WHEN dg.N_COMP IS NULL THEN ru.FECHA_REMITO   -- sin fila: día del remito
                ELSE dg.FECHA_GUIA END                         AS FECHA_REC,
           CASE WHEN dg.N_COMP IS NOT NULL AND dg.FECHA_GUIA IS NULL
                THEN 1 ELSE 0 END                              AS SIN_GUIA,
           CASE WHEN dg.N_COMP IS NOT NULL THEN 1 ELSE 0 END   AS CON_FILA
    INTO #RR
    FROM #RU ru
    LEFT JOIN #DG dg ON dg.N_COMP = ru.N_COMP;

    -- Remito sin fila en un pedido que SÍ tiene remitos en despacho: se asume
    -- que viajó con la siguiente guía del pedido (la primera con fecha >= al
    -- remito). Si no, la fecha del remito lo dejaría como una "recepción"
    -- propia anterior a la guía y el pedido saldría PARCIAL sin serlo.
    UPDATE r SET FECHA_REC = ISNULL(nx.F, r.FECHA_REC)
    FROM #RR r
    OUTER APPLY (
        SELECT MIN(r2.FECHA_REC) AS F
        FROM #RR r2
        WHERE r2.TALON_PED = r.TALON_PED AND r2.NRO_PEDIDO = r.NRO_PEDIDO
          AND r2.CON_FILA = 1
          AND r2.FECHA_REC >= r.FECHA_REMITO
    ) nx
    WHERE r.CON_FILA = 0;

    -- ── 7. Primera recepción por pedido ───────────────────────────────────
    ;WITH X AS (
        SELECT TALON_PED, NRO_PEDIDO,
               MIN(FECHA_REC)                                           AS REC1,
               COUNT(DISTINCT FECHA_REC)                                AS GUIAS,
               SUM(UNID)                                                AS UNID_REMITOS_TOTAL,
               MIN(CASE WHEN SIN_GUIA = 1 THEN FECHA_REMITO END)        AS REMITO_SIN_GUIA_MAS_VIEJO
        FROM #RR
        GROUP BY TALON_PED, NRO_PEDIDO
    )
    SELECT x.*,
           (SELECT SUM(r.UNID) FROM #RR r
             WHERE r.TALON_PED = x.TALON_PED AND r.NRO_PEDIDO = x.NRO_PEDIDO
               AND r.FECHA_REC = x.REC1)                                AS UNID_REC1,
           (SELECT COUNT(*) FROM dbo.RO_T_CALENDARIO k
             WHERE k.DIA_LABORAL = 1
               AND k.FECHA >  x.REMITO_SIN_GUIA_MAS_VIEJO
               AND k.FECHA <= @HOY)                                     AS HAB_SIN_GUIA
    INTO #PR
    FROM X x;

    -- Estado y unidades que cuentan para el KPI
    ALTER TABLE #PED ADD ESTADO VARCHAR(20), UNID_KPI FLOAT, UNID_REC1 FLOAT,
                         FECHA_REC1 DATE, GUIAS INT, UNID_REMITOS_TOTAL FLOAT;

    UPDATE p SET
        FECHA_REC1         = pr.REC1,
        GUIAS              = pr.GUIAS,
        UNID_REC1          = pr.UNID_REC1,
        UNID_REMITOS_TOTAL = pr.UNID_REMITOS_TOTAL,
        ESTADO = CASE
            WHEN pr.REC1 IS NULL AND pr.HAB_SIN_GUIA <= @TOPE_SIN_GUIA THEN 'EN CURSO'
            WHEN pr.REC1 IS NULL THEN CASE WHEN p.UNID_PENDIENTES <= 0 THEN 'COMPLETO' ELSE 'PARCIAL' END
            WHEN pr.UNID_REC1 >= p.UNID_PEDIDAS - 0.001 THEN 'COMPLETO'
            ELSE 'PARCIAL' END,
        UNID_KPI = CASE
            WHEN pr.REC1 IS NULL AND pr.HAB_SIN_GUIA <= @TOPE_SIN_GUIA THEN NULL
            WHEN pr.REC1 IS NULL THEN p.UNID_PEDIDAS - p.UNID_PENDIENTES
            WHEN pr.UNID_REC1 > p.UNID_PEDIDAS THEN p.UNID_PEDIDAS
            ELSE pr.UNID_REC1 END
    FROM #PED p
    LEFT JOIN #PR pr ON pr.TALON_PED = p.TALON_PED AND pr.NRO_PEDIDO = p.NRO_PEDIDO;

    -- Sin remitos encontrados en el paso 5 (no debería pasar): criterio anterior
    UPDATE #PED SET
        ESTADO   = CASE WHEN UNID_PENDIENTES <= 0 THEN 'COMPLETO' ELSE 'PARCIAL' END,
        UNID_KPI = UNID_PEDIDAS - UNID_PENDIENTES
    WHERE ESTADO IS NULL;

    -- ── Result set 1: KPIs ────────────────────────────────────────────────
    SELECT
        @FECHA                                                          AS FECHA,
        @FECHA_MAX                                                      AS FECHA_MAX,
        CAST(ISNULL((SELECT SUM(CANTIDAD) FROM #R), 0) AS DECIMAL(18,0)) AS UNID_REMITIDAS,
        (SELECT COUNT(DISTINCT N_COMP) FROM #R)                         AS REMITOS,
        (SELECT COUNT(*) FROM #PED)                                     AS PEDIDOS,
        CAST(ISNULL((SELECT SUM(UNID_REMITO) FROM #RP WHERE NRO_PEDIDO IS NOT NULL), 0) AS DECIMAL(18,0)) AS UNID_CON_PEDIDO,
        CAST(ISNULL((SELECT SUM(UNID_REMITO) FROM #RP WHERE NRO_PEDIDO IS NULL), 0)     AS DECIMAL(18,0)) AS UNID_SIN_PEDIDO,
        (SELECT COUNT(DISTINCT N_COMP) FROM #RP WHERE NRO_PEDIDO IS NULL)               AS REMITOS_SIN_PEDIDO,
        -- Primera recepción (sin los EN CURSO)
        CAST((SELECT CASE WHEN SUM(UNID_PEDIDAS) > 0 THEN SUM(UNID_KPI) / SUM(UNID_PEDIDAS) END
              FROM #PED WHERE ESTADO <> 'EN CURSO') AS DECIMAL(10,4))  AS FILL_RATE,
        (SELECT COUNT(*) FROM #PED WHERE ESTADO = 'COMPLETO')           AS PED_COMPLETOS,
        (SELECT COUNT(*) FROM #PED WHERE ESTADO <> 'EN CURSO')          AS PED_MEDIDOS,
        (SELECT COUNT(*) FROM #PED WHERE ESTADO = 'EN CURSO')           AS PED_EN_CURSO,
        (SELECT COUNT(*) FROM #PED WHERE GUIAS > 1)                     AS PED_VARIAS_GUIAS,
        -- Criterio anterior (lo remitido a hoy, todos los pedidos): comparación
        CAST((SELECT CASE WHEN SUM(UNID_PEDIDAS) > 0
                          THEN 1.0 - SUM(UNID_PENDIENTES) / SUM(UNID_PEDIDAS) END FROM #PED) AS DECIMAL(10,4)) AS FILL_RATE_A_HOY,
        (SELECT COUNT(*) FROM #PED
          WHERE ABS(ISNULL(UNID_REMITOS_TOTAL, 0) - (UNID_PEDIDAS - UNID_PENDIENTES)) > 0.5) AS PED_DIF_CONTROL,
        CAST(0.95 AS DECIMAL(5,2))                                      AS META,
        @KITS_OK                                                        AS KITS_OK;

    -- ── Result set 2: apertura por canal y tipo ───────────────────────────
    ;WITH P AS (   -- un pedido cuenta en el canal/tipo de su remito
        SELECT DISTINCT rp.CANAL, rp.TIPO_FACTURACION, p.TALON_PED, p.NRO_PEDIDO,
               p.UNID_PEDIDAS, p.UNID_KPI, p.ESTADO
        FROM #RP rp JOIN #PED p ON p.NRO_PEDIDO = rp.NRO_PEDIDO AND p.TALON_PED = rp.TALON_PED
    ), U AS (
        SELECT CANAL, TIPO_FACTURACION, SUM(UNID_REMITO) AS UNID_REMITIDAS,
               COUNT(DISTINCT N_COMP) AS REMITOS
        FROM #RP GROUP BY CANAL, TIPO_FACTURACION
    ), K AS (      -- kits del remito, en el canal/tipo del remito
        SELECT r.CANAL, r.TIPO_FACTURACION, SUM(k.KITS) AS KITS, SUM(k.UNID_KIT) AS UNID_KIT
        FROM (SELECT DISTINCT N_COMP, CANAL, TIPO_FACTURACION FROM #R) r
        JOIN #K k ON k.N_COMP = r.N_COMP COLLATE DATABASE_DEFAULT
        GROUP BY r.CANAL, r.TIPO_FACTURACION
    )
    SELECT u.CANAL, u.TIPO_FACTURACION,
           CAST(u.UNID_REMITIDAS AS DECIMAL(18,0))                       AS UNID_REMITIDAS,
           CAST(MAX(k.KITS)     AS DECIMAL(18,0))                        AS KITS,
           CAST(MAX(k.UNID_KIT) AS DECIMAL(18,0))                        AS UNID_KIT,
           u.REMITOS,
           COUNT(p.NRO_PEDIDO)                                           AS PEDIDOS,
           SUM(CASE WHEN p.ESTADO = 'COMPLETO' THEN 1 ELSE 0 END)        AS PED_COMPLETOS,
           SUM(CASE WHEN p.ESTADO = 'EN CURSO' THEN 1 ELSE 0 END)        AS PED_EN_CURSO,
           CAST(CASE WHEN SUM(CASE WHEN p.ESTADO <> 'EN CURSO' THEN p.UNID_PEDIDAS END) > 0
                     THEN SUM(CASE WHEN p.ESTADO <> 'EN CURSO' THEN p.UNID_KPI END)
                        / SUM(CASE WHEN p.ESTADO <> 'EN CURSO' THEN p.UNID_PEDIDAS END) END AS DECIMAL(10,4)) AS FILL_RATE
    FROM U u
    LEFT JOIN P p ON p.CANAL = u.CANAL AND p.TIPO_FACTURACION = u.TIPO_FACTURACION
    LEFT JOIN K k ON k.CANAL = u.CANAL AND k.TIPO_FACTURACION = u.TIPO_FACTURACION
    GROUP BY u.CANAL, u.TIPO_FACTURACION, u.UNID_REMITIDAS, u.REMITOS
    ORDER BY u.UNID_REMITIDAS DESC;

    -- ── Result set 3: detalle remito × pedido ─────────────────────────────
    SELECT
        rp.N_COMP,
        LTRIM(RTRIM(rp.NRO_PEDIDO))                         AS NRO_PEDIDO,
        rp.TALON_PED,
        p.FECHA_PEDI,
        ISNULL(p.CLIENTE, rp.CLIENTE_REMITO)                AS CLIENTE,
        rp.CANAL,
        rp.TIPO_FACTURACION,
        p.ESTADO_TANGO,
        CAST(rp.UNID_REMITO AS DECIMAL(18,1))               AS UNID_REMITO,
        CAST(p.UNID_PEDIDAS AS DECIMAL(18,0))               AS UNID_PEDIDAS,
        CAST(p.UNID_PEDIDAS - p.UNID_PENDIENTES AS DECIMAL(18,0)) AS UNID_REMITIDAS_ACUM,
        CAST(p.UNID_PENDIENTES AS DECIMAL(18,0))            AS UNID_PENDIENTES,
        -- % del KPI: primera recepción (NULL si EN CURSO)
        CAST(CASE WHEN p.UNID_PEDIDAS > 0 AND p.UNID_KPI IS NOT NULL
                  THEN p.UNID_KPI / p.UNID_PEDIDAS END AS DECIMAL(10,4)) AS CUMPL,
        -- Lo remitido a hoy (informativo)
        CAST(CASE WHEN p.UNID_PEDIDAS > 0
                  THEN 1.0 - p.UNID_PENDIENTES / p.UNID_PEDIDAS END AS DECIMAL(10,4)) AS CUMPL_A_HOY,
        p.FECHA_REC1                                        AS FECHA_1RA_RECEPCION,
        CAST(p.UNID_REC1 AS DECIMAL(18,0))                  AS UNID_1RA_RECEPCION,
        p.GUIAS,
        CASE WHEN rp.NRO_PEDIDO IS NULL  THEN 'SIN PEDIDO'
             WHEN p.NRO_PEDIDO IS NULL   THEN 'SIN DATOS'
             ELSE p.ESTADO END                              AS ESTADO
    FROM #RP rp
    LEFT JOIN #PED p ON p.NRO_PEDIDO = rp.NRO_PEDIDO AND p.TALON_PED = rp.TALON_PED
    ORDER BY rp.N_COMP, rp.NRO_PEDIDO;

    DROP TABLE #R; DROP TABLE #M; DROP TABLE #RP; DROP TABLE #PED; DROP TABLE #K;
    DROP TABLE #RN; DROP TABLE #MA; DROP TABLE #RU; DROP TABLE #DG; DROP TABLE #RR; DROP TABLE #PR;
END;
GO
