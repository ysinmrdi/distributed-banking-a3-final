$ErrorActionPreference = 'Stop'
$base='http://127.0.0.1:18085'
$before=[decimal](Invoke-RestMethod "$base/balance/A0500").balance
$id='idem-'+[guid]::NewGuid().ToString('N')
$json=@{request_id=$id;account_id='A0500';amount='1.00'}|ConvertTo-Json -Compress
$a=Invoke-RestMethod "$base/deposit" -Method Post -Body $json -ContentType 'application/json'
$b=Invoke-RestMethod "$base/deposit" -Method Post -Body $json -ContentType 'application/json'
$after=[decimal](Invoke-RestMethod "$base/balance/A0500").balance
if ($after -ne ($before + 1)) { throw "Duplicate effect detected: before=$before after=$after" }
if ($a.balance -ne $b.balance) { throw 'Duplicate response differed' }
Write-Host 'PASS: duplicate deposit affected account exactly once.' -ForegroundColor Green
$id='cross-'+[guid]::NewGuid().ToString('N')
$fromBefore=[decimal](Invoke-RestMethod "$base/balance/A0500").balance
$toBefore=[decimal](Invoke-RestMethod "$base/balance/A1500").balance
$json=@{request_id=$id;from_account='A0500';to_account='A1500';amount='1.00'}|ConvertTo-Json -Compress
$a=Invoke-RestMethod "$base/transfer" -Method Post -Body $json -ContentType 'application/json'
$b=Invoke-RestMethod "$base/transfer" -Method Post -Body $json -ContentType 'application/json'
if ($a.transaction_id -ne $b.transaction_id) { throw 'Cross-shard duplicate created a new transaction' }
if ($a.state -ne 'COMPLETED' -or $b.state -ne 'COMPLETED') { throw 'Transaction is not completed: inspect status by ID' }
$fromAfter=[decimal](Invoke-RestMethod "$base/balance/A0500").balance
$toAfter=[decimal](Invoke-RestMethod "$base/balance/A1500").balance
if (($fromAfter -ne ($fromBefore - 1)) -or ($toAfter -ne ($toBefore + 1))) { throw 'Cross-shard duplicate had incorrect effect' }
Write-Host 'PASS: duplicate cross-shard transfer affected both accounts exactly once.' -ForegroundColor Green
