Clear-Host
write-host "Starting script at $(Get-Date)"

# Generate unique random suffix
[string]$suffix =  -join ((48..57) + (97..122) | Get-Random -Count 7 | % {[char]$_})
$resourceGroupName = "msl-$suffix"

# Handle cases where the user has multiple subscriptions
$subs = Get-AzSubscription | Select-Object
if($subs.GetType().IsArray -and $subs.length -gt 1){
    Write-Host "You have multiple Azure subscriptions - please select the one you want to use:"
    for($i = 0; $i -lt $subs.length; $i++)
    {
            Write-Host "[$($i)]: $($subs[$i].Name) (ID = $($subs[$i].Id))"
    }
    $selectedIndex = -1
    $selectedValidIndex = 0
    while ($selectedValidIndex -ne 1)
    {
            $enteredValue = Read-Host("Enter 0 to $($subs.Length - 1)")
            if (-not ([string]::IsNullOrEmpty($enteredValue)))
            {
                if ([int]$enteredValue -in (0..$($subs.Length - 1)))
                {
                    $selectedIndex = [int]$enteredValue
                    $selectedValidIndex = 1
                }
                else
                {
                    Write-Output "Please enter a valid subscription number."
                }
            }
            else
            {
                Write-Output "Please enter a valid subscription number."
            }
    }
    $selectedSub = $subs[$selectedIndex].Id
    Select-AzSubscription -SubscriptionId $selectedSub
    az account set --subscription $selectedSub
}


# Register resource providers
Write-Host "Registering resource providers...";
$provider_list = "Microsoft.Storage", "Microsoft.Compute", "Microsoft.Databricks"
foreach ($provider in $provider_list){
    $result = Register-AzResourceProvider -ProviderNamespace $provider
    $status = $result.RegistrationState
    Write-Host "$provider : $status"
}


# Choose a region
Write-Host "Preparing to deploy. This may take several minutes...";
$delay = 0, 30, 60, 90, 120 | Get-Random
Start-Sleep -Seconds $delay # random delay to stagger requests from multi-student classes

# Get a list of locations for Azure Databricks
$supported_regions = "eastus","centralus"
$locations = @(Get-AzLocation | Where-Object {
    $_.Providers -contains "Microsoft.Databricks" -and
    $_.Providers -contains "Microsoft.Compute" -and
    $_.Location -in $supported_regions
})
if ($locations.Count -eq 0) {
    Write-Host "Neither eastus nor centralus is available to this subscription for Azure Databricks."
    exit 1
}
$max_index = $locations.Count - 1
$rand = (0..$max_index) | Get-Random

# Start with preferred region if specified, otherwise choose one at random
if ($args.count -gt 0 -And $args[0] -in $locations.Location)
{
    $Region = $args[0]
}
else {
    $Region = $locations.Get($rand).Location
}

# Try to create an Azure Databricks workspace in a region that has capacity
$stop = 0
$tried_regions = New-Object Collections.Generic.List[string]
while ($stop -ne 1){
    write-host "Trying $Region..."
    # Check that the required SKU is available
    $skuOK = 1
    $skus = Get-AzComputeResourceSku $Region | Where-Object {$_.ResourceType -eq "VirtualMachines" -and $_.Name -eq "Standard_D4ds_v5"}
    if ($skus.length -gt 0)
    {
        $r = $skus.Restrictions
        if ($r -ne $null)
        {
            $skuOK = 0
            Write-Host $r[0].ReasonCode
        }
    }
    # Get the available quota
    $available_quota = 0
    if ($skuOK -eq 1)
        {
            $quota = @(Get-AzVMUsage -Location $Region).where{$_.name.LocalizedValue -match 'Standard DDSv5 Family vCPUs'}
            $cores =  $quota.currentvalue
            $maxcores = $quota.limit
            write-host "$cores of $maxcores cores in use."
            $available_quota = $quota.limit - $quota.currentvalue
        }
    if (($available_quota -lt 8) -or ($skuOK -eq 0))
    {
        Write-Host "$Region has insufficient capacity."
        $tried_regions.Add($Region)
        $locations = @($locations | Where-Object {$_.Location -notin $tried_regions})
        if ($locations.Count -gt 0){
            $rand = (0..$($locations.Count - 1)) | Get-Random
            $Region = $locations.Get($rand).Location
            $stop = 0
        }
        else {
            Write-Host "Could not create a Databricks workspace."
            Write-Host "Try using the Azure portal to add one to the $resourceGroupName resource group."
            $stop = 1
        }
    }
    else {
        Write-Host "Creating $resourceGroupName resource group ..."
        New-AzResourceGroup -Name $resourceGroupName -Location $Region | Out-Null
        $dbworkspace = "databricks-$suffix"
        Write-Host "Creating $dbworkspace Azure Databricks workspace in $resourceGroupName resource group..."
        # Try SKUs in order of preference. Lab subscriptions often have an Azure Policy
        # that blocks some Databricks SKUs (error: "disallowed by policy").
        # Force one SKU with the 2nd argument, e.g.  ./setup.ps1 eastus trial
        if ($args.count -gt 1) { $sku_list = @($args[1]) } else { $sku_list = "premium", "trial" }
        $created = $false
        foreach ($sku in $sku_list) {
            Write-Host "Trying SKU '$sku'..."
            try {
                New-AzDatabricksWorkspace -Name $dbworkspace -ResourceGroupName $resourceGroupName -Location $Region -Sku $sku -WarningAction SilentlyContinue -ErrorAction Stop | Out-Null
                Write-Host "Created $dbworkspace with SKU '$sku'."
                $created = $true
                break
            }
            catch {
                if ($_.Exception.Message -match "disallowed by policy|RequestDisallowedByPolicy") {
                    Write-Host "SKU '$sku' is blocked by an Azure Policy in this subscription."
                }
                else {
                    Write-Host "Failed with SKU '$sku': $($_.Exception.Message)"
                }
            }
        }
        if (-not $created) {
            Write-Host "Could not create a Databricks workspace with any of these SKUs: $($sku_list -join ', ')."
            Write-Host "Check which SKUs your subscription's policy allows, or ask your lab provider."
        }
        $stop = 1
    }
}


write-host "Script completed at $(Get-Date)"
