USE [POWER_BI_CONTROL];
GO
-- ============================================================
-- 09a_sync_pedido_ingreso.sql
-- Tabla RO_T_PEDIDO_INGRESO + SP RO_SP_SYNC_PEDIDO_INGRESO
--
-- Momento real de carga de cada pedido, para el corte de las 12 hs de
-- RO_SP_DESPACHO. Ninguna tabla de BI trae la hora del pedido
-- (BI_T_DESPACHO_PEDIDOS.FECHA_PEDIDO viene sin hora, verificado el
-- 30/11/2026). Sale de Tango, vía linked server XL-TANGO:
--   LAKER_SA.dbo.GVA21.FECHA_INGRESO (fecha, hora 00:00)
--                    + HORA_INGRESO  (VARCHAR(6) 'HHMMSS')
-- FECHA_PEDI no sirve como fuente principal: es la fecha comercial del
-- pedido y puede ser del día anterior a la carga (ej. 29/11 23:57 cargado
-- el 30/11 00:32).
-- Excepción: los pedidos que Tango genera solos (talonarios 97 locales y
-- franquicias, 120, 94 mayoristas) traen FECHA_INGRESO = 1800-01-01 pero
-- HORA_INGRESO válida (verificado el 30/11/2026: pedido 97-0000300098194,
-- FECHA_PEDI 31/10 16:13:49, HORA_INGRESO 161349). Para esos se usa la
-- fecha de FECHA_PEDI + HORA_INGRESO.
--
-- COD_CLIENT (GVA21): para cruzar con el cronograma de despacho
-- (RO_FECHA_DESPACHO_CRONO_NORMAL), que está por código de cliente y no
-- por nombre (agregado el 30/11/2026).
--
-- Cronograma de despacho: LAKER_SA.dbo.RO_FECHA_DESPACHO_CRONO_NORMAL vive
-- en Tango (XL-TANGO). Se copia en cada sync a RO_T_CRONO_DESPACHO (una
-- fila por cliente y día de salida; DIA_SEMANA 1=Dom … 7=Sáb, igual que
-- RO_T_CALENDARIO). Es chica (~400 filas, repetidas): se reemplaza entera.
-- Si Tango no responde, queda la última copia.
--
-- Sucursales: [XL-LAKERBIS].LOCALES_LAKERS.dbo.SUCURSALES_LAKERS se copia a
-- RO_T_SUCURSAL_CLIENTE (una fila por COD_CLIENT: NRO_SUCURSAL y nombre del
-- local). Sirve para mostrar el local en vez de la razón social en
-- franquicias (ej. VIVALEA S.R.L. tiene dos locales). Si un código figura
-- en varias sucursales, gana la habilitada y, entre ellas, la de número más
-- alto (la más nueva). Agregado el 30/11/2026.
-- HABILITADO_CONT = 0: local que todavía no abrió (ej. OESTE/Haedo, 85, el
-- 30/11/2026: es el único con 0; los abiertos, también los recientes, 1).
--
-- Carga incremental: sin @DESDE, re-lee desde el día anterior al último
-- día cargado (toma los pedidos que entraron después de la última corrida).
-- La primera vez se corre a mano con @DESDE = '2025-01-01' (backfill, en
-- tramos de un mes). RO_SP_DESPACHO la llama en cada ejecución.
-- No devuelve result sets ni PRINT con @SILENCIOSO = 1 (lo llama el tablero).
-- Si Tango no responde, no toca la tabla y no falla.
-- ============================================================

IF OBJECT_ID('dbo.RO_T_PEDIDO_INGRESO','U') IS NULL
BEGIN
    CREATE TABLE dbo.RO_T_PEDIDO_INGRESO (
        TALON_PED          INT          NOT NULL,
        NRO_PEDIDO         VARCHAR(20)  NOT NULL,   -- sin espacios (LTRIM/RTRIM)
        FECHA_INGRESO      DATE         NOT NULL,
        FECHA_HORA_INGRESO DATETIME     NULL,       -- NULL si HORA_INGRESO no es HHMMSS válido
        FECHA_SYNC         DATETIME     NOT NULL DEFAULT GETDATE(),
        CONSTRAINT PK_RO_T_PEDIDO_INGRESO PRIMARY KEY CLUSTERED (NRO_PEDIDO, TALON_PED)
    );
    CREATE NONCLUSTERED INDEX IX_RO_T_PEDIDO_INGRESO_FECHA
        ON dbo.RO_T_PEDIDO_INGRESO (FECHA_INGRESO);
    PRINT 'Tabla RO_T_PEDIDO_INGRESO creada.';
END
ELSE
    PRINT 'Tabla RO_T_PEDIDO_INGRESO ya existe.';
GO

IF OBJECT_ID('dbo.RO_T_CRONO_DESPACHO','U') IS NULL
BEGIN
    CREATE TABLE dbo.RO_T_CRONO_DESPACHO (
        COD_CLIENT VARCHAR(20) NOT NULL,
        DIA_SEMANA TINYINT     NOT NULL,   -- 1=Dom, 2=Lun … 7=Sáb
        FECHA_SYNC DATETIME    NOT NULL DEFAULT GETDATE(),
        CONSTRAINT PK_RO_T_CRONO_DESPACHO PRIMARY KEY CLUSTERED (COD_CLIENT, DIA_SEMANA)
    );
    PRINT 'Tabla RO_T_CRONO_DESPACHO creada.';
END
GO

IF OBJECT_ID('dbo.RO_T_SUCURSAL_CLIENTE','U') IS NULL
BEGIN
    CREATE TABLE dbo.RO_T_SUCURSAL_CLIENTE (
        COD_CLIENT    VARCHAR(20)  NOT NULL,
        NRO_SUCURSAL  INT          NULL,
        DESC_SUCURSAL VARCHAR(100) NULL,
        CANAL         VARCHAR(50)  NULL,
        FECHA_SYNC    DATETIME     NOT NULL DEFAULT GETDATE(),
        CONSTRAINT PK_RO_T_SUCURSAL_CLIENTE PRIMARY KEY CLUSTERED (COD_CLIENT)
    );
    PRINT 'Tabla RO_T_SUCURSAL_CLIENTE creada.';
END
GO

IF COL_LENGTH('dbo.RO_T_SUCURSAL_CLIENTE', 'HABILITADO_CONT') IS NULL
BEGIN
    ALTER TABLE dbo.RO_T_SUCURSAL_CLIENTE ADD HABILITADO_CONT BIT NULL;
    PRINT 'Columna HABILITADO_CONT agregada.';
END
GO

IF COL_LENGTH('dbo.RO_T_PEDIDO_INGRESO', 'COD_CLIENT') IS NULL
BEGIN
    ALTER TABLE dbo.RO_T_PEDIDO_INGRESO ADD COD_CLIENT VARCHAR(20) NULL;
    PRINT 'Columna COD_CLIENT agregada: correr el backfill de nuevo.';
END
GO

IF OBJECT_ID('dbo.RO_SP_SYNC_PEDIDO_INGRESO','P') IS NOT NULL
    DROP PROCEDURE dbo.RO_SP_SYNC_PEDIDO_INGRESO;
GO

CREATE PROCEDURE dbo.RO_SP_SYNC_PEDIDO_INGRESO
    @DESDE      DATE = NULL,   -- NULL = incremental
    @SILENCIOSO BIT  = 1
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @HASTA DATE = DATEADD(DAY, 1, CAST(GETDATE() AS DATE));

    IF @DESDE IS NULL
        SELECT @DESDE = ISNULL(DATEADD(DAY, -1, MAX(FECHA_INGRESO)), '2025-01-01')
        FROM dbo.RO_T_PEDIDO_INGRESO;

    -- Un solo sync a la vez: si otra sesión (otro usuario del tablero) ya
    -- está sincronizando, esta no espera y sigue con lo que hay.
    DECLARE @LOCK INT;
    EXEC @LOCK = sp_getapplock @Resource = 'RO_SP_SYNC_PEDIDO_INGRESO',
                               @LockMode = 'Exclusive', @LockOwner = 'Session',
                               @LockTimeout = 0;
    IF @LOCK < 0 RETURN;

    CREATE TABLE #T (
        TALON_PED     INT,
        NRO_PEDIDO    VARCHAR(20) COLLATE DATABASE_DEFAULT,
        FECHA_INGRESO DATETIME,
        HORA_INGRESO  VARCHAR(10) COLLATE DATABASE_DEFAULT,
        COD_CLIENT    VARCHAR(20) COLLATE DATABASE_DEFAULT
    );

    DECLARE @D DATE = @DESDE, @H DATE, @Q NVARCHAR(MAX), @SQL NVARCHAR(MAX), @N INT, @TOTAL INT = 0,
            @DS VARCHAR(10), @MSG NVARCHAR(2048);

    -- Tramos de un mes: el backfill no trae todo en una sola consulta remota.
    WHILE @D < @HASTA
    BEGIN
        SET @H  = DATEADD(MONTH, 1, @D);
        SET @DS = CONVERT(CHAR(10), @D, 120);   -- RAISERROR no acepta DATE
        IF @H > @HASTA SET @H = @HASTA;

        -- Fecha de ingreso efectiva: FECHA_INGRESO, o FECHA_PEDI si viene en 1800.
        SET @Q = N'SELECT TALON_PED, LTRIM(RTRIM(NRO_PEDIDO)),
                   CASE WHEN FECHA_INGRESO >= ''19000101'' THEN FECHA_INGRESO ELSE FECHA_PEDI END,
                   LTRIM(RTRIM(HORA_INGRESO)),
                   LTRIM(RTRIM(COD_CLIENT))
            FROM LAKER_SA.dbo.GVA21
            WHERE (FECHA_INGRESO >= ''' + CONVERT(CHAR(8), @D, 112) + N'''
                   AND FECHA_INGRESO <  ''' + CONVERT(CHAR(8), @H, 112) + N''')
               OR (FECHA_INGRESO <  ''19000101''
                   AND FECHA_PEDI >= ''' + CONVERT(CHAR(8), @D, 112) + N'''
                   AND FECHA_PEDI <  ''' + CONVERT(CHAR(8), @H, 112) + N''')';
        -- OPENQUERY (no INSERT…EXEC AT) para no abrir transacción distribuida.
        SET @SQL = N'INSERT INTO #T SELECT * FROM OPENQUERY([XL-TANGO], '''
                 + REPLACE(@Q, '''', '''''') + N''')';

        BEGIN TRY
            TRUNCATE TABLE #T;
            EXEC sp_executesql @SQL;

            BEGIN TRANSACTION;

            DELETE p
            FROM dbo.RO_T_PEDIDO_INGRESO p
            JOIN #T t ON t.NRO_PEDIDO = p.NRO_PEDIDO COLLATE DATABASE_DEFAULT
                     AND t.TALON_PED  = p.TALON_PED;

            INSERT INTO dbo.RO_T_PEDIDO_INGRESO (TALON_PED, NRO_PEDIDO, FECHA_INGRESO, FECHA_HORA_INGRESO, COD_CLIENT)
            SELECT
                TALON_PED,
                NRO_PEDIDO,
                CAST(MIN(FECHA_INGRESO) AS DATE),
                MIN(CASE WHEN h.HHMMSS LIKE '[0-2][0-9][0-5][0-9][0-5][0-9]'
                         THEN DATEADD(SECOND,
                                  CAST(LEFT(h.HHMMSS, 2)           AS INT) * 3600
                                + CAST(SUBSTRING(h.HHMMSS, 3, 2)   AS INT) * 60
                                + CAST(RIGHT(h.HHMMSS, 2)          AS INT),
                                  CAST(CAST(FECHA_INGRESO AS DATE) AS DATETIME))
                    END),
                MAX(COD_CLIENT)
            FROM #T
            CROSS APPLY (SELECT RIGHT('000000' + ISNULL(HORA_INGRESO, ''), 6) AS HHMMSS) h
            WHERE NRO_PEDIDO IS NOT NULL AND TALON_PED IS NOT NULL
            GROUP BY TALON_PED, NRO_PEDIDO;

            SET @N = @@ROWCOUNT;
            COMMIT;
            SET @TOTAL += @N;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK;
            IF @SILENCIOSO = 0
            BEGIN
                SET @MSG = ERROR_MESSAGE();
                RAISERROR('RO_SP_SYNC_PEDIDO_INGRESO: falló el tramo desde %s: %s', 10, 1, @DS, @MSG) WITH NOWAIT;
            END;
            BREAK;   -- Tango no responde: no seguir; la próxima corrida retoma
        END CATCH;

        IF @SILENCIOSO = 0
            RAISERROR('Tramo %s: %d pedidos', 0, 1, @DS, @N) WITH NOWAIT;
        SET @D = @H;
    END;

    -- ── Cronograma de despacho (copia completa) ──────────────────────────
    CREATE TABLE #C (
        COD_CLIENT VARCHAR(20) COLLATE DATABASE_DEFAULT,
        LUNES INT, MARTES INT, MIERCOLES INT, JUEVES INT, VIERNES INT, SABADO INT
    );
    SET @Q = N'SELECT DISTINCT LTRIM(RTRIM(COD_CLIENT)),
                   CAST(LUNES AS INT), CAST(MARTES AS INT), CAST(MIERCOLES AS INT),
                   CAST(JUEVES AS INT), CAST(VIERNES AS INT), CAST(SABADO AS INT)
               FROM LAKER_SA.dbo.RO_FECHA_DESPACHO_CRONO_NORMAL
               WHERE COD_CLIENT IS NOT NULL';
    SET @SQL = N'INSERT INTO #C SELECT * FROM OPENQUERY([XL-TANGO], '''
             + REPLACE(@Q, '''', '''''') + N''')';
    BEGIN TRY
        EXEC sp_executesql @SQL;
        IF EXISTS (SELECT 1 FROM #C)   -- vacía = algo raro: no pisar la copia
        BEGIN
            BEGIN TRANSACTION;
            DELETE FROM dbo.RO_T_CRONO_DESPACHO;
            INSERT INTO dbo.RO_T_CRONO_DESPACHO (COD_CLIENT, DIA_SEMANA)
            SELECT DISTINCT c.COD_CLIENT, v.DIA
            FROM #C c
            CROSS APPLY (VALUES (2, c.LUNES), (3, c.MARTES), (4, c.MIERCOLES),
                                (5, c.JUEVES), (6, c.VIERNES), (7, c.SABADO)) v(DIA, MARCA)
            WHERE ISNULL(v.MARCA, 0) <> 0 AND c.COD_CLIENT <> '';
            SET @N = @@ROWCOUNT;
            COMMIT;
            IF @SILENCIOSO = 0
                RAISERROR('Cronograma: %d días de salida', 0, 1, @N) WITH NOWAIT;
        END;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        IF @SILENCIOSO = 0
        BEGIN
            SET @MSG = ERROR_MESSAGE();
            RAISERROR('RO_SP_SYNC_PEDIDO_INGRESO: falló el cronograma: %s', 10, 1, @MSG) WITH NOWAIT;
        END;
    END CATCH;

    -- ── Sucursales (copia completa, desde XL-LAKERBIS) ────────────────────
    CREATE TABLE #S (
        COD_CLIENT    VARCHAR(20)  COLLATE DATABASE_DEFAULT,
        NRO_SUCURSAL  INT,
        DESC_SUCURSAL VARCHAR(100) COLLATE DATABASE_DEFAULT,
        CANAL         VARCHAR(50)  COLLATE DATABASE_DEFAULT,
        HABILITADO    INT,
        HABILITADO_CONT INT
    );
    SET @Q = N'SELECT LTRIM(RTRIM(cod_client)), CAST(NRO_SUCURSAL AS INT),
                   LTRIM(RTRIM(DESC_SUCURSAL)), LTRIM(RTRIM(CANAL)), CAST(HABILITADO AS INT),
                   CAST(HABILITADO_CONT AS INT)
               FROM LOCALES_LAKERS.dbo.SUCURSALES_LAKERS
               WHERE cod_client IS NOT NULL';
    SET @SQL = N'INSERT INTO #S SELECT * FROM OPENQUERY([XL-LAKERBIS], '''
             + REPLACE(@Q, '''', '''''') + N''')';
    BEGIN TRY
        EXEC sp_executesql @SQL;
        IF EXISTS (SELECT 1 FROM #S)
        BEGIN
            BEGIN TRANSACTION;
            DELETE FROM dbo.RO_T_SUCURSAL_CLIENTE;
            INSERT INTO dbo.RO_T_SUCURSAL_CLIENTE (COD_CLIENT, NRO_SUCURSAL, DESC_SUCURSAL, CANAL, HABILITADO_CONT)
            SELECT COD_CLIENT, NRO_SUCURSAL, DESC_SUCURSAL, CANAL, HABILITADO_CONT
            FROM (
                SELECT *, ROW_NUMBER() OVER (PARTITION BY COD_CLIENT
                                             ORDER BY ISNULL(HABILITADO, 0) DESC, NRO_SUCURSAL DESC) AS RN
                FROM #S
                WHERE COD_CLIENT <> ''
            ) x
            WHERE RN = 1;
            SET @N = @@ROWCOUNT;
            COMMIT;
            IF @SILENCIOSO = 0
                RAISERROR('Sucursales: %d códigos de cliente', 0, 1, @N) WITH NOWAIT;
        END;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        IF @SILENCIOSO = 0
        BEGIN
            SET @MSG = ERROR_MESSAGE();
            RAISERROR('RO_SP_SYNC_PEDIDO_INGRESO: fallaron las sucursales: %s', 10, 1, @MSG) WITH NOWAIT;
        END;
    END CATCH;

    EXEC sp_releaseapplock @Resource = 'RO_SP_SYNC_PEDIDO_INGRESO', @LockOwner = 'Session';

    IF @SILENCIOSO = 0
        PRINT 'Sync pedidos ingreso: ' + CAST(@TOTAL AS VARCHAR(20)) + ' pedidos — ' + CONVERT(VARCHAR(20), GETDATE(), 120);
END;
GO

PRINT 'Creado. Backfill (una vez): EXEC dbo.RO_SP_SYNC_PEDIDO_INGRESO @DESDE = ''2025-01-01'', @SILENCIOSO = 0;';
GO
