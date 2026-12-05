/*============================================================================
  中央庫：擋住抓取排程身分 extdata-job-identity 的結構變更（資料庫層 DDL 觸發程序）
  ----------------------------------------------------------------------------
  【為什麼】20261205-001 收成最小權限後，它對三張 *_stage 表仍有 ALTER（TRUNCATE 要用）。
           對資料表有 ALTER 就能在表上 CREATE TRIGGER；觸發程序跟著表算 dbo 擁有，
           它自己 INSERT 一列讓觸發程序執行，觸發程序內存取同為 dbo 擁有的授權金鑰、
           客戶、配額、用量表時擁有權鏈成立、權限檢查整段略過（DENY 也擋不住）。
           2026-12-05 本機實證：直接 UPDATE api_client 被拒，經暫存表觸發程序成功改成 active。
  【做什麼】資料庫層 DDL 觸發程序：這個身分做 建／改／刪觸發程序、改表、改名、建／改／刪索引
           一律回滾並報錯。TRUNCATE 不是 DDL 事件，不受影響；其他使用者的 DDL 不受影響。
  【定位】  過渡防線（列舉擋法）。根本解是 TRUNCATE 改 DELETE 並收回 ALTER（另案）。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫。
  【安全性】冪等（CREATE OR ALTER），不動資料與權限。
  【還原】  DROP TRIGGER trg_extdata_job_identity_ddl_guard ON DATABASE;
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER TRIGGER trg_extdata_job_identity_ddl_guard ON DATABASE
FOR CREATE_TRIGGER, ALTER_TRIGGER, DROP_TRIGGER,
    ALTER_TABLE, RENAME,
    CREATE_INDEX, ALTER_INDEX, DROP_INDEX
AS
BEGIN
    SET NOCOUNT ON;
    IF USER_NAME() = N'extdata-job-identity'
    BEGIN
        ROLLBACK;
        THROW 50010, N'extdata-job-identity 不得變更資料表結構、索引或觸發程序', 1;
    END
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.triggers WHERE name = N'trg_extdata_job_identity_ddl_guard' AND parent_class = 0 AND is_disabled = 0)
    THROW 50011, N'事後檢查失敗：DDL 觸發程序不存在或已停用', 1;

SELECT t.name, t.is_disabled, e.type_desc AS 事件
  FROM sys.triggers t
  JOIN sys.trigger_events e ON e.object_id = t.object_id
 WHERE t.name = N'trg_extdata_job_identity_ddl_guard'
 ORDER BY e.type_desc;
GO
