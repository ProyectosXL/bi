USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- 09_sp_despacho.sql
-- RO_SP_DESPACHO
-- Área 6b: Eficacia de despacho. Fuente: RO_T_DESPACHO_PEDIDOS.
--
-- Definiciones (27/11/2026: solo se mide lo despachado):
--   Despachado = ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO'),
--     que son los únicos estados con FECHA_GUIA. Entra al período por
--     FECHA_GUIA. Un comprobante entra a la medición el día que se despacha
--     y no se mueve más de mes.
--     Los DEMORADO (vencidos sin guía) ya NO entran en la eficacia: se ven
--     en Planificación → "Pedidos demorados".
--     Los PENDIENTE con guía (137 comprobantes, ene-2025 a nov-2026) tampoco
--     entran: no tienen PROX_DESPACHO, así que no hay fecha comprometida
--     contra la cual medirlos (verificado el 27/11/2026).
--   Eficacia = comprobantes EN TERMINO / comprobantes despachados.
--   Desvío (días) = DATEDIFF(día, FECHA_GUIA, PROX_DESPACHO) → negativo = tarde.
--   Atraso prom. = promedio del desvío, solo de los FUERA DE PLAZO.
--   Unidad de medida: comprobante (N_COMP), no pedido. Un remito con varios
--     pedidos es FUERA DE PLAZO si alguno lo es; su desvío es el peor (#COMP).
--     Los promedios son por comprobante, no por fila.
--
--   Vencidos sin despachar (RS5/RS6 + COMP_VENCIDOS_SIN_DESP): se siguen
--     devolviendo, pero el front los tiene ocultos. No entran en la eficacia.
--     Universo = DEMORADO con PROX_DESPACHO en el rango; DIAS usa HOY.
--
-- Nota: el tablero ya no coincide con la medida DAX EFICACIA DESPACHO de
--   Power BI, que sigue contando DEMORADO en el denominador (decisión 27/11/2026).
-- ============================================================

IF OBJECT_ID('dbo.RO_SP_DESPACHO','P') IS NOT NULL
    DROP PROCEDURE dbo.RO_SP_DESPACHO;
GO

CREATE PROCEDURE dbo.RO_SP_DESPACHO
    @FECHA_DESDE DATE,
    @FECHA_HASTA DATE,
    @CANAL   NVARCHAR(100) = NULL,       -- NULL = todos
    @CLIENTE NVARCHAR(200) = NULL,       -- NULL = todos
    @TIPO    NVARCHAR(50)  = NULL        -- NULL = todos los tipos de remisión
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @HOY DATE = CAST(GETDATE() AS DATE);
    -- Rango semiabierto [desde, hasta+1): no pierde el último día si las fechas traen hora.
    DECLARE @HASTA_EXCL DATE = DATEADD(DAY, 1, @FECHA_HASTA);

    -- RO_T_DESPACHO_PEDIDOS no tiene tipo de remisión: sale del pedido en
    -- BI_EFICIENCIA_LOGISTICA (un pedido tiene un solo tipo).
    -- Acotado a lo que se usa: el rango y la evolución (desde el 1-ene del año anterior).
    -- PROX_DESPACHO se mantiene solo para los vencidos sin despachar (ocultos).
    DECLARE @MIN DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) - 1, 1, 1);
    IF @FECHA_DESDE < @MIN SET @MIN = @FECHA_DESDE;

    SELECT d.*
    INTO #D
    FROM dbo.RO_T_DESPACHO_PEDIDOS d
    WHERE (d.FECHA_GUIA >= @MIN
           OR (d.ESTADO_DESPACHO = 'DEMORADO' AND d.PROX_DESPACHO >= @FECHA_DESDE AND d.PROX_DESPACHO < @HASTA_EXCL))
      AND (@CANAL   IS NULL OR d.CANAL   = @CANAL)
      AND (@CLIENTE IS NULL OR d.CLIENTE = @CLIENTE)
      AND (@TIPO    IS NULL OR EXISTS (
            SELECT 1 FROM dbo.BI_EFICIENCIA_LOGISTICA e
            WHERE e.NRO_PEDIDO = d.NRO_PEDIDO
              AND e.TALON_PED  = d.TALON_PED
              AND e.TIPO_FACTURACION = @TIPO))
    OPTION (RECOMPILE);   -- plan según @CANAL/@CLIENTE/@TIPO reales

    -- ── Despachados a nivel COMPROBANTE (una fila por N_COMP) ─────────────
    -- La tabla tiene una fila por pedido dentro del remito. Un remito con varios
    -- pedidos puede tener fechas comprometidas distintas, y entonces mezcla
    -- EN TERMINO y FUERA DE PLAZO (131 comprobantes en 2026, verificado el
    -- 27/11/2026: mismo cliente, misma guía). Regla: si una fila está FUERA DE
    -- PLAZO, todo el comprobante lo está. El desvío es el de la fila más atrasada.
    -- Cubre el rango y la evolución.
    SELECT
        N_COMP,
        MAX(CLIENTE)    AS CLIENTE,
        MAX(CANAL)      AS CANAL,
        MIN(FECHA_GUIA) AS FECHA_GUIA,
        CASE WHEN MAX(CASE WHEN ESTADO_DESPACHO = 'FUERA DE PLAZO' THEN 1 ELSE 0 END) = 1
             THEN 'FUERA DE PLAZO' ELSE 'EN TERMINO' END       AS ESTADO_DESPACHO,
        MIN(DATEDIFF(DAY, FECHA_GUIA, PROX_DESPACHO))          AS DESVIO
    INTO #COMP
    FROM #D
    WHERE ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO')
      AND FECHA_GUIA >= @MIN
    GROUP BY N_COMP;

    -- ── Universo "despachados" del rango (KPIs, canal, cliente) ───────────
    SELECT *
    INTO #DESP
    FROM #COMP
    WHERE FECHA_GUIA >= @FECHA_DESDE AND FECHA_GUIA < @HASTA_EXCL;

    -- ── Vencidos sin despachar (oculto en el front; no entra en la eficacia) ─
    SELECT
        CLIENTE, CANAL, NRO_PEDIDO, N_COMP, PROX_DESPACHO, FECHA_GUIA, ESTADO_DESPACHO,
        DATEDIFF(DAY, @HOY, PROX_DESPACHO) AS DIAS
    INTO #DEM
    FROM #D
    WHERE ESTADO_DESPACHO = 'DEMORADO'
      AND PROX_DESPACHO >= @FECHA_DESDE AND PROX_DESPACHO < @HASTA_EXCL;

    -- ── Result set 1: KPIs totales ────────────────────────────────────────
    SELECT
        CAST(
            (SELECT CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
                  / NULLIF(COUNT(DISTINCT N_COMP), 0)
             FROM #DESP)
        AS DECIMAL(10,4))                                                              AS EFICACIA,
        (SELECT COUNT(DISTINCT N_COMP) FROM #DESP)                                     AS COMP_DESPACHADOS,
        (SELECT COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'FUERA DE PLAZO' THEN N_COMP END) FROM #DESP) AS COMP_FUERA_PLAZO,
        (SELECT AVG(CAST(DESVIO AS FLOAT)) FROM #DESP)                                 AS DESVIO_PROM_GUIA,
        (SELECT AVG(CAST(DESVIO AS FLOAT)) FROM #DESP WHERE ESTADO_DESPACHO = 'FUERA DE PLAZO') AS ATRASO_PROM_FUERA_PLAZO,
        -- Ocultos en el front
        (SELECT COUNT(DISTINCT N_COMP) FROM #DEM)                                      AS COMP_VENCIDOS_SIN_DESP,
        (SELECT AVG(CAST(DIAS AS FLOAT)) FROM #DEM)                                    AS DIAS_PROM_VENCIDOS,
        CAST(0.95 AS DECIMAL(5,2))                                                     AS META;

    -- ── Result set 2: eficacia por canal ──────────────────────────────────
    SELECT
        CANAL,
        COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS ENTERMINO,
        COUNT(DISTINCT N_COMP)                                                   AS TOTAL,
        CAST(
            CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
            / NULLIF(COUNT(DISTINCT N_COMP), 0)
        AS DECIMAL(10,4))                                                        AS EFICACIA
    FROM #DESP
    GROUP BY CANAL
    ORDER BY CANAL;

    -- ── Result set 3: eficacia por cliente (apertura) ─────────────────────
    SELECT TOP 500
        CLIENTE,
        COUNT(DISTINCT N_COMP)                                                   AS TOTAL,
        COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS ENTERMINO,
        CAST(
            CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
            / NULLIF(COUNT(DISTINCT N_COMP), 0)
        AS DECIMAL(10,4))                                                        AS EFICACIA,
        AVG(CAST(DESVIO AS FLOAT))                                               AS DESVIO_PROM
    FROM #DESP
    GROUP BY CLIENTE
    ORDER BY EFICACIA ASC, TOTAL DESC;

    -- ── Result set 4: despachados fuera de plazo, por pedido ──────────────
    -- A nivel fila (pedido dentro del remito): se listan solo los pedidos que
    -- salieron tarde, no los que salieron a tiempo en el mismo comprobante.
    SELECT TOP 500
        CLIENTE,
        NRO_PEDIDO,
        N_COMP,
        CAST(PROX_DESPACHO AS DATE) AS PROX_DESPACHO,
        CAST(FECHA_GUIA    AS DATE) AS FECHA_GUIA,
        ESTADO_DESPACHO,
        DATEDIFF(DAY, FECHA_GUIA, PROX_DESPACHO) AS DESVIO
    FROM #D
    WHERE ESTADO_DESPACHO = 'FUERA DE PLAZO'
      AND FECHA_GUIA >= @FECHA_DESDE AND FECHA_GUIA < @HASTA_EXCL
    ORDER BY DESVIO ASC;

    -- ── Result set 5: vencidos sin despachar por cliente (oculto) ─────────
    SELECT TOP 500
        CLIENTE,
        AVG(CAST(DIAS AS FLOAT))      AS DIAS_PROM,
        COUNT(DISTINCT NRO_PEDIDO)    AS PEDIDOS
    FROM #DEM
    GROUP BY CLIENTE
    ORDER BY DIAS_PROM ASC;

    -- ── Result set 6: vencidos sin despachar por pedido (oculto) ──────────
    SELECT TOP 500
        CLIENTE,
        NRO_PEDIDO,
        N_COMP,
        CAST(PROX_DESPACHO AS DATE) AS PROX_DESPACHO,
        CAST(FECHA_GUIA    AS DATE) AS FECHA_GUIA,
        ESTADO_DESPACHO,
        DIAS
    FROM #DEM
    ORDER BY DIAS ASC;

    -- ── Result set 7: evolución mensual por FECHA_GUIA (año actual + anterior)
    DECLARE @EVOL_DESDE DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) - 1, 1, 1);
    DECLARE @EVOL_HASTA DATE = DATEFROMPARTS(YEAR(@FECHA_HASTA) + 1, 1, 1);

    -- Meses con carga completa en la tabla. La tabla tiene un hueco: ago-2025
    -- parcial, sep-2025 con 15 comprobantes, vacía de oct-2025 al 28/10/2026 y
    -- oct-2026 con solo 3 días (verificado el 27/11/2026). Un mes se muestra si
    -- la tabla SIN FILTROS tiene ≥ 300 comprobantes despachados ese mes (lo
    -- normal es ~2.400–4.200). El umbral mide cobertura de carga, no volumen
    -- filtrado: así un canal o cliente chico no pierde sus meses. El mes en
    -- curso se muestra siempre.
    DECLARE @MIN_COMP_MES INT = 300;

    SELECT YEAR(FECHA_GUIA) AS ANIO, MONTH(FECHA_GUIA) AS MES
    INTO #MES_OK
    FROM dbo.RO_T_DESPACHO_PEDIDOS
    WHERE ESTADO_DESPACHO IN ('EN TERMINO','FUERA DE PLAZO')
      AND FECHA_GUIA >= @EVOL_DESDE AND FECHA_GUIA < @EVOL_HASTA
    GROUP BY YEAR(FECHA_GUIA), MONTH(FECHA_GUIA)
    HAVING COUNT(DISTINCT N_COMP) >= @MIN_COMP_MES
        OR (YEAR(FECHA_GUIA) = YEAR(@HOY) AND MONTH(FECHA_GUIA) = MONTH(@HOY));

    SELECT
        YEAR(FECHA_GUIA)  AS ANIO,
        MONTH(FECHA_GUIA) AS MES,
        COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS ENTERMINO,
        COUNT(DISTINCT N_COMP)                                                   AS TOTAL,
        CAST(
            CAST(COUNT(DISTINCT CASE WHEN ESTADO_DESPACHO = 'EN TERMINO' THEN N_COMP END) AS FLOAT)
            / NULLIF(COUNT(DISTINCT N_COMP), 0)
        AS DECIMAL(10,4))                                                        AS EFICACIA
    FROM #COMP c
    WHERE FECHA_GUIA >= @EVOL_DESDE AND FECHA_GUIA < @EVOL_HASTA
      AND EXISTS (SELECT 1 FROM #MES_OK m
                  WHERE m.ANIO = YEAR(c.FECHA_GUIA) AND m.MES = MONTH(c.FECHA_GUIA))
    GROUP BY YEAR(FECHA_GUIA), MONTH(FECHA_GUIA)
    ORDER BY ANIO, MES;

    DROP TABLE #MES_OK;
    DROP TABLE #DESP;
    DROP TABLE #COMP;
    DROP TABLE #DEM;
    DROP TABLE #D;
END;
GO
