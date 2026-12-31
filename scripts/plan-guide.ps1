# SMO's per-table index extended-property query gets a pathological plan under the default cardinality
# estimator on some SQL Server versions (~5 s per table). This plan guide pins the legacy estimator for
# that one statement only; a database-wide setting would make SMO's trigger query compile for ~15 s instead.
$SmoPlanGuideName = 'increment_snapshots_smo_index_extended_properties'

# Exact statement text emitted by SMO 17.100 (SqlServer module 22.4.x). Plan guides only match on identical
# text, and it has mixed line endings, so it is base64 encoded to survive git/editor normalization.
$SmoPlanGuideStatement = 'KEBfbXNwYXJhbV8wIG52YXJjaGFyKDQwMDApLEBfbXNwYXJhbV8xIG52YXJjaGFyKDQwMDApLEBfbXNwYXJhbV8yIG52YXJjaGFyKDQwMDApLEBfbXNwYXJhbV8zIG52YXJjaGFyKDQwMDApKVNFTEVDVApDQVNUKA0KICAgICAgICBzZXJ2ZXJwcm9wZXJ0eShOJ1NlcnZlcm5hbWUnKQ0KICAgICAgIEFTIHN5c25hbWUpIEFTIFtTZXJ2ZXJfTmFtZV0sCmRiX25hbWUoKSBBUyBbRGF0YWJhc2VfTmFtZV0sClNDSEVNQV9OQU1FKHRibC5zY2hlbWFfaWQpIEFTIFtUYWJsZV9TY2hlbWFdLAp0YmwubmFtZSBBUyBbVGFibGVfTmFtZV0sCmkubmFtZSBBUyBbSW5kZXhfTmFtZV0sCnAubmFtZSBBUyBbTmFtZV0sCnAudmFsdWUgQVMgW1ZhbHVlXQpGUk9NCnN5cy50YWJsZXMgQVMgdGJsCklOTkVSIEpPSU4gc3lzLmluZGV4ZXMgQVMgaSBPTiAoaS5pbmRleF9pZCA+IEBfbXNwYXJhbV8wIGFuZCBpLmlzX2h5cG90aGV0aWNhbCA9IEBfbXNwYXJhbV8xKSBBTkQgKGkub2JqZWN0X2lkPXRibC5vYmplY3RfaWQpCkxFRlQgT1VURVIgSk9JTiBzeXMua2V5X2NvbnN0cmFpbnRzIEFTIGsgT04gay5wYXJlbnRfb2JqZWN0X2lkID0gaS5vYmplY3RfaWQgQU5EIGsudW5pcXVlX2luZGV4X2lkID0gaS5pbmRleF9pZApJTk5FUiBKT0lOIHN5cy5leHRlbmRlZF9wcm9wZXJ0aWVzIEFTIHAgT04gcC5tYWpvcl9pZD1DQVNFIChpLmlzX3ByaW1hcnlfa2V5ICsgMippLmlzX3VuaXF1ZV9jb25zdHJhaW50KSBXSEVOIDAgVEhFTiBpLm9iamVjdF9pZCBFTFNFIGsub2JqZWN0X2lkIEVORCBBTkQgcC5taW5vcl9pZD1DQVNFIChpLmlzX3ByaW1hcnlfa2V5ICsgMippLmlzX3VuaXF1ZV9jb25zdHJhaW50KSBXSEVOIDAgVEhFTiBDQVNUKGkuaW5kZXhfaWQgQVMgaW50KSBFTFNFIDAgRU5EIEFORCBwLmNsYXNzPUNBU0UgKGkuaXNfcHJpbWFyeV9rZXkgKyAyKmkuaXNfdW5pcXVlX2NvbnN0cmFpbnQpIFdIRU4gMCBUSEVOIDcgRUxTRSAxIEVORApXSEVSRQoodGJsLm5hbWU9QF9tc3BhcmFtXzIgYW5kIFNDSEVNQV9OQU1FKHRibC5zY2hlbWFfaWQpPUBfbXNwYXJhbV8zKQpPUkRFUiBCWQpbRGF0YWJhc2VfTmFtZV0gQVNDLFtUYWJsZV9TY2hlbWFdIEFTQyxbVGFibGVfTmFtZV0gQVNDLFtJbmRleF9OYW1lXSBBU0MsW05hbWVdIEFTQw=='

function Invoke-PlanGuideSql {
    param (
        [string]$instanceName,
        [string]$dbName,
        [string]$sql,
        [hashtable]$parameters = @{}
    )

    $connection = New-Object System.Data.SqlClient.SqlConnection "Server=$instanceName;Database=$dbName;Integrated Security=True;"
    $connection.Open()
    try {
        $command = $connection.CreateCommand()
        $command.CommandText = $sql
        foreach ($key in $parameters.Keys) {
            $null = $command.Parameters.AddWithValue($key, $parameters[$key])
        }
        return $command.ExecuteScalar()
    }
    finally {
        $connection.Close()
    }
}

function Enable-SmoPlanGuide {
    param (
        [string]$instanceName,
        [string]$dbName
    )

    $text = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($SmoPlanGuideStatement))
    $split = $text.IndexOf(')SELECT')

    try {
        Invoke-PlanGuideSql -instanceName $instanceName -dbName $dbName -parameters @{
            '@name'   = $SmoPlanGuideName
            '@stmt'   = $text.Substring($split + 1)
            '@params' = $text.Substring(1, $split - 1)
        } -sql @"
IF EXISTS (SELECT 1 FROM sys.plan_guides WHERE name = @name) EXEC sp_control_plan_guide N'DROP', @name;
EXEC sp_create_plan_guide @name = @name, @stmt = @stmt, @type = N'SQL', @module_or_batch = NULL, @params = @params,
    @hints = N'OPTION (USE HINT(''FORCE_LEGACY_CARDINALITY_ESTIMATION''))';
"@ | Out-Null
        return $true
    }
    catch {
        Write-Host "::warning::Could not create plan guide '$SmoPlanGuideName'; table snapshots may be slow. $($_.Exception.GetBaseException().Message)"
        return $false
    }
}

# Must run before Disable-SmoPlanGuide: dropping a plan guide evicts the plans that used it.
function Assert-SmoPlanGuideUsed {
    param (
        [string]$instanceName,
        [string]$dbName
    )

    try {
        $count = Invoke-PlanGuideSql -instanceName $instanceName -dbName $dbName -parameters @{ '@name' = $SmoPlanGuideName } -sql @"
WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
SELECT COUNT(*)
FROM sys.dm_exec_cached_plans AS cp
CROSS APPLY sys.dm_exec_sql_text(cp.plan_handle) AS st
CROSS APPLY sys.dm_exec_query_plan(cp.plan_handle) AS qp
WHERE cp.objtype = N'Prepared'
  -- cheap text filter first; parsing every cached plan's XML takes seconds
  AND st.text LIKE N'%sys.extended_properties AS p%'
  AND qp.query_plan.exist('//StmtSimple[@PlanGuideName = sql:variable("@name")]') = 1;
"@
        if ($count -eq 0) {
            Write-Host "::warning::Plan guide '$SmoPlanGuideName' was not used by any query. SMO's query text has likely changed (SqlServer module upgrade), so table snapshots may be slow. Re-capture the statement in scripts/plan-guide.ps1."
        }
    }
    catch {
        Write-Host "::warning::Could not verify plan guide '$SmoPlanGuideName' usage (requires VIEW SERVER STATE). $($_.Exception.GetBaseException().Message)"
    }
}

function Disable-SmoPlanGuide {
    param (
        [string]$instanceName,
        [string]$dbName
    )

    try {
        Invoke-PlanGuideSql -instanceName $instanceName -dbName $dbName -parameters @{ '@name' = $SmoPlanGuideName } -sql @"
IF EXISTS (SELECT 1 FROM sys.plan_guides WHERE name = @name) EXEC sp_control_plan_guide N'DROP', @name;
"@ | Out-Null
    }
    catch {
        Write-Host "::warning::Could not drop plan guide '$SmoPlanGuideName'. $($_.Exception.GetBaseException().Message)"
    }
}
