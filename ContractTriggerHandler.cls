/**
* @description Trigger Handler for Contract object
* Updated with new status values and approval logic
* Status values: Draft, Submitted_for_Approval, Sent_to_Client, Signed_Executed, Terminated_Cancelled, Manager_Reviewed
* Approval_Status__c values: Approved, Rejected (Manager only field)
* Includes manual approval history update and PDF email logic
*/
public with sharing class ContractTriggerHandler {
    
    // Status constants
    private static final String STATUS_DRAFT = 'Draft';
    private static final String STATUS_SUBMITTED_FOR_APPROVAL = 'Submitted_for_Approval';
    private static final String STATUS_MANAGER_REVIEWED = 'Manager_Reviewed';
    private static final String STATUS_SENT_TO_CLIENT = 'Sent_to_Client';
    private static final String STATUS_SIGNED_EXECUTED = 'Signed_Executed';
    private static final String STATUS_TERMINATED_CANCELLED = 'Terminated_Cancelled';
    
    // Approval Status constants (Manager only field)
    private static final String APPROVAL_APPROVED = 'Approved';
    private static final String APPROVAL_REJECTED = 'Rejected';
    
    // Email template constants
    private static final String TEMPLATE_APPROVAL_SUBMISSION = 'Contract_Approval';
    private static final String TEMPLATE_APPROVED = 'Contract_Approved';
    private static final String TEMPLATE_REJECTED = 'Contract_Rejected';
    
    private static Boolean isProcessing = false;
    public static Boolean bypassValidation = false;
    
    /**
    * MAIN HANDLER - After Update
    */
    public static void handleAfterUpdate(List<Contract> newContracts, Map<Id, Contract> oldContractMap) {
        
        if (newContracts == null || newContracts.isEmpty() || oldContractMap == null) {
            return;
        }
        
        if (isProcessing || bypassValidation) {
            System.debug('Skipping processing - flag is set');
            return;
        }
        
        isProcessing = true;
        
        try {
            Id currentUserId = UserInfo.getUserId();
            Boolean isSystemAdmin = isSystemAdministrator(currentUserId);
            
            System.debug('=== CONTRACT AFTER UPDATE HANDLER ===');
            System.debug('Current User: ' + currentUserId);
            System.debug('Is System Admin: ' + isSystemAdmin);
            
            List<Id> contractIdsToSubmit = new List<Id>();
            Set<Id> contractIdsToRecall = new Set<Id>();
            Map<Id, Contract> contractsToRevert = new Map<Id, Contract>();
            List<Contract> contractsToUpdate = new List<Contract>();
            Set<Id> contractIdsApproved = new Set<Id>();
            Set<Id> contractIdsRejected = new Set<Id>();
            Set<Id> contractIdsSubmittedForApproval = new Set<Id>();
            Set<Id> contractIdsUnlockedAfterRejection = new Set<Id>();
            
            // Track manual approval status changes
            Set<Id> manuallyApprovedContracts = new Set<Id>();
            Set<Id> manuallyRejectedContracts = new Set<Id>();
            
            Set<Id> ownerIds = new Set<Id>();
            for (Contract c : newContracts) {
                ownerIds.add(c.OwnerId);
            }
            Map<Id, Id> ownerToManagerMap = getOwnerManagerMap(ownerIds);
            
            // Process each contract
            for (Contract newContract : newContracts) {
                Contract oldContract = oldContractMap.get(newContract.Id);
                
                if (oldContract == null) continue;
                
                Boolean statusChanged = newContract.Status != oldContract.Status;
                Boolean approvalStatusChanged = newContract.Approval_Status__c != oldContract.Approval_Status__c;
                Boolean hasOtherChanges = hasNonStatusFieldChanged(newContract, oldContract);
                
                System.debug('--- Processing Contract: ' + newContract.Id);
                System.debug('Old Status: ' + oldContract.Status + ' → New Status: ' + newContract.Status);
                System.debug('Old Approval: ' + oldContract.Approval_Status__c + ' → New Approval: ' + newContract.Approval_Status__c);
                
                Boolean isNowApproved = (newContract.Approval_Status__c == APPROVAL_APPROVED);
                Boolean isNowRejected = (newContract.Approval_Status__c == APPROVAL_REJECTED);
                Boolean isNowSubmittedForApproval = (newContract.Status == STATUS_SUBMITTED_FOR_APPROVAL);
                Boolean wasInSubmittedForApproval = (oldContract.Status == STATUS_SUBMITTED_FOR_APPROVAL);
                Boolean isNowSignedExecuted = (newContract.Status == STATUS_SIGNED_EXECUTED);
                
                // Track status changes for email notifications
                if (statusChanged && isNowSubmittedForApproval) {
                    contractIdsSubmittedForApproval.add(newContract.Id);
                    System.debug('✓ Contract moved to Submitted_for_Approval - will send submission email: ' + newContract.Id);
                }
                
                // Track approval status changes - when manager approves/rejects, set status to Manager_Reviewed
                if (approvalStatusChanged && isNowApproved) {
                    contractIdsApproved.add(newContract.Id);
                    System.debug('✓ Contract approved - will send approval email and set to Manager_Reviewed: ' + newContract.Id);
                    
                    // Check if this is a manual approval (manager changed field directly)
                    List<ProcessInstanceWorkitem> workitems = [
                        SELECT Id 
                        FROM ProcessInstanceWorkitem 
                        WHERE ProcessInstance.TargetObjectId = :newContract.Id
                        AND ProcessInstance.Status = 'Pending'
                        LIMIT 1
                    ];
                    
                    if (!workitems.isEmpty()) {
                        manuallyApprovedContracts.add(newContract.Id);
                        System.debug('  → Manual approval detected - will update approval history');
                    }
                    
                    // Set status to Manager_Reviewed when approved
                    Contract updateContract = new Contract(Id = newContract.Id);
                    updateContract.Status = STATUS_MANAGER_REVIEWED;
                    contractsToUpdate.add(updateContract);
                }
                
                if (approvalStatusChanged && isNowRejected) {
                    contractIdsRejected.add(newContract.Id);
                    contractIdsUnlockedAfterRejection.add(newContract.Id);
                    System.debug('✓ Contract rejected - will send rejection email, set to Manager_Reviewed and unlock: ' + newContract.Id);
                    
                    // Check if this is a manual rejection (manager changed field directly)
                    List<ProcessInstanceWorkitem> workitems = [
                        SELECT Id 
                        FROM ProcessInstanceWorkitem 
                        WHERE ProcessInstance.TargetObjectId = :newContract.Id
                        AND ProcessInstance.Status = 'Pending'
                        LIMIT 1
                    ];
                    
                    if (!workitems.isEmpty()) {
                        manuallyRejectedContracts.add(newContract.Id);
                        System.debug('  → Manual rejection detected - will update approval history');
                    }
                    
                    // Set status to Manager_Reviewed when rejected
                    Contract updateContract = new Contract(Id = newContract.Id);
                    updateContract.Status = STATUS_MANAGER_REVIEWED;
                    contractsToUpdate.add(updateContract);
                }
                
                // Validate Client_Response__c for Signed/Executed status
                if (isNowSignedExecuted && newContract.Client_Response__c != 'Signed_Executed') {
                    newContract.addError('Status cannot be Signed/Executed unless Client_Response__c is also Signed/Executed.');
                    continue;
                }
                
                // System Admin can do anything
                if (isSystemAdmin) {
                    System.debug('System Admin - allowing all changes');
                    continue;
                }
                
                Id managerId = ownerToManagerMap.get(newContract.OwnerId);
                Boolean isOwner = (currentUserId == newContract.OwnerId);
                Boolean isManager = (currentUserId == managerId);
                
                System.debug('Is Owner: ' + isOwner + ', Is Manager: ' + isManager);
                
                Boolean shouldRevert = false;
                String revertReason = '';
                
                // ========== VALIDATION RULES ==========
                
                // RULE 1: Records in Signed/Executed or Terminated/Cancelled are PERMANENTLY LOCKED
                if (oldContract.Status == STATUS_SIGNED_EXECUTED || oldContract.Status == STATUS_TERMINATED_CANCELLED) {
                    if (hasOtherChanges || statusChanged) {
                        shouldRevert = true;
                        revertReason = 'Record is permanently locked (' + oldContract.Status + '). Contact System Administrator.';
                        System.debug('BLOCKING: Final status - no edits allowed');
                    }
                }
                
                // RULE 2: OWNER can only edit in Draft or after Rejection (when unlocked by manager)
                else if (isOwner) {
                    // Owner can edit in Draft
                    if (oldContract.Status == STATUS_DRAFT) {
                        System.debug('ALLOWED: Owner editing in Draft status');
                        // Owner can submit for approval (will be handled by standard approval process)
                    }
                    // Owner can edit after rejection (when status moves from Submitted_for_Approval to Draft)
                    else if (oldContract.Status == STATUS_SUBMITTED_FOR_APPROVAL && oldContract.Approval_Status__c == APPROVAL_REJECTED) {
                        System.debug('ALLOWED: Owner editing after rejection');
                    }
                    // Owner can edit in Manager_Reviewed status (after manager has reviewed)
                    else if (oldContract.Status == STATUS_MANAGER_REVIEWED) {
                        System.debug('ALLOWED: Owner editing in Manager_Reviewed status');
                    }
                    // Owner CANNOT edit in Submitted_for_Approval (locked for approval)
                    else if (oldContract.Status == STATUS_SUBMITTED_FOR_APPROVAL) {
                        if (hasOtherChanges || statusChanged) {
                            shouldRevert = true;
                            revertReason = 'Record is locked for approval. Only your manager can approve or reject.';
                            System.debug('BLOCKING: Owner cannot edit while in Submitted_for_Approval');
                        }
                    }
                    // Owner cannot edit in other statuses
                    else {
                        if (hasOtherChanges || statusChanged) {
                            shouldRevert = true;
                            revertReason = 'You cannot edit this contract in ' + oldContract.Status + ' status.';
                            System.debug('BLOCKING: Owner cannot edit in status: ' + oldContract.Status);
                        }
                    }
                    
                    // CRITICAL: Owner can NEVER edit Approval_Status__c field
                    if (approvalStatusChanged) {
                        shouldRevert = true;
                        revertReason = 'You cannot modify Approval Status. Only manager can approve or reject.';
                        System.debug('BLOCKING: Owner cannot change Approval_Status__c');
                    }
                }
                
                // RULE 3: MANAGER can edit Approval_Status__c during Submitted_for_Approval
                else if (isManager) {
                    if (oldContract.Status == STATUS_SUBMITTED_FOR_APPROVAL) {
                        // Manager can change Approval_Status__c field ONLY
                        if (approvalStatusChanged) {
                            System.debug('ALLOWED: Manager changing Approval_Status__c during Submitted_for_Approval');
                        }
                        
                        // Manager cannot change other fields (except Approval_Status__c)
                        if (hasOtherChanges || statusChanged) {
                            shouldRevert = true;
                            revertReason = 'Manager can only update Approval Status field during approval.';
                            System.debug('BLOCKING: Manager cannot change other fields during approval');
                        }
                    } else {
                        // Manager cannot edit outside Submitted_for_Approval status
                        if (hasOtherChanges || statusChanged || approvalStatusChanged) {
                            shouldRevert = true;
                            revertReason = 'Manager can only approve/reject contracts in Submitted for Approval status.';
                            System.debug('BLOCKING: Manager cannot edit outside Submitted_for_Approval status');
                        }
                    }
                }
                
                // RULE 4: Non-owner and non-manager cannot edit
                else {
                    if (hasOtherChanges || statusChanged || approvalStatusChanged) {
                        shouldRevert = true;
                        revertReason = 'You do not have permission to edit this contract.';
                        System.debug('BLOCKING: Non-owner, non-manager cannot edit');
                    }
                }
                
                // Execute revert if validation failed
                if (shouldRevert) {
                    System.debug('WILL REVERT: ' + revertReason);
                    contractsToRevert.put(newContract.Id, oldContract);
                    newContract.addError(revertReason);
                    continue;
                }
                
                System.debug('ALLOWED: Changes approved for contract: ' + newContract.Id);
            }
            
            // ========== PROCESS MANUAL APPROVAL STATUS CHANGES ==========
            // When manager manually updates Approval_Status__c field, 
            // process the approval workitem to update approval history
            if (!manuallyApprovedContracts.isEmpty()) {
                System.debug('=== PROCESSING MANUAL APPROVALS FOR HISTORY UPDATE ===');
                ContractApprovalHelper.handleManualApprovalStatusChange(manuallyApprovedContracts, true);
            }

            if (!manuallyRejectedContracts.isEmpty()) {
                System.debug('=== PROCESSING MANUAL REJECTIONS FOR HISTORY UPDATE ===');
                ContractApprovalHelper.handleManualApprovalStatusChange(manuallyRejectedContracts, false);
            }
            
            // Execute operations in order
            if (!contractIdsToRecall.isEmpty()) {
                System.debug('=== RECALLING APPROVALS ===');
                recallApprovals(contractIdsToRecall);
            }
            
            if (!contractsToRevert.isEmpty()) {
                System.debug('=== SCHEDULING REVERTS VIA QUEUEABLE ===');
                System.enqueueJob(new ContractRevertJob(contractsToRevert));
            }
            
            if (!contractsToUpdate.isEmpty()) {
                System.debug('=== UPDATING CONTRACT STATUSES ===');
                bypassValidation = true;
                try {
                    update contractsToUpdate;
                } finally {
                    bypassValidation = false;
                }
            }
            
            // Send emails for Submitted_for_Approval (submission) with PDF attachment
            if (!contractIdsSubmittedForApproval.isEmpty()) {
                System.debug('=== SENDING SUBMITTED FOR APPROVAL EMAILS WITH PDF ===');
                sendSubmissionEmailsWithPDF(contractIdsSubmittedForApproval);
            }
            
            // ========== SEND EMAILS (AVOID DUPLICATES) ==========
            // Only send emails for contracts that were NOT processed by manual approval handler
            // because handleManualApprovalStatusChange() already sends emails with PDF
            
            Set<Id> emailApprovedContracts = new Set<Id>();
            Set<Id> emailRejectedContracts = new Set<Id>();

            for (Id cId : contractIdsApproved) {
                if (!manuallyApprovedContracts.contains(cId)) {
                    emailApprovedContracts.add(cId);
                }
            }

            for (Id cId : contractIdsRejected) {
                if (!manuallyRejectedContracts.contains(cId)) {
                    emailRejectedContracts.add(cId);
                }
            }

            // Send emails for Approved (only non-manual ones)
            if (!emailApprovedContracts.isEmpty()) {
                System.debug('=== SENDING APPROVAL COMPLETION EMAILS (NON-MANUAL) ===');
                sendCompletionEmailsDirect(emailApprovedContracts, TEMPLATE_APPROVED);
            }

            // Send emails for Rejected (only non-manual ones)
            if (!emailRejectedContracts.isEmpty()) {
                System.debug('=== SENDING REJECTION EMAILS (NON-MANUAL) ===');
                sendCompletionEmailsDirect(emailRejectedContracts, TEMPLATE_REJECTED);
            }
            
        } finally {
            isProcessing = false;
        }
    }
    
    /**
    * Send submission emails with PDF attachment for contracts submitted for approval
    */
    private static void sendSubmissionEmailsWithPDF(Set<Id> contractIds) {
        try {
            List<Contract> contracts = [
                SELECT Id, ContractNumber, Status, Approval_Status__c, OwnerId
                FROM Contract
                WHERE Id IN :contractIds
            ];
            
            if (!contracts.isEmpty()) {
                System.debug('Sending submission emails with PDF for ' + contracts.size() + ' contracts');
                sendEmails(contracts, TEMPLATE_APPROVAL_SUBMISSION);
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Error in sendSubmissionEmailsWithPDF: ' + e.getMessage());
        }
    }
    
    /**
    * Send completion emails with specific template name
    */
    private static void sendCompletionEmailsDirect(Set<Id> contractIds, String templateName) {
        try {
            List<Contract> contracts = [
                SELECT Id, ContractNumber, Status, Approval_Status__c, OwnerId
                FROM Contract
                WHERE Id IN :contractIds
            ];
            
            if (!contracts.isEmpty()) {
                System.debug('Sending emails using template: ' + templateName + ' for ' + contracts.size() + ' contracts');
                sendEmails(contracts, templateName);
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Error in sendCompletionEmailsDirect: ' + e.getMessage());
        }
    }
    
    /**
    * QUEUEABLE JOB - Revert unauthorized changes
    */
    public class ContractRevertJob implements Queueable {
        private Map<Id, Contract> contractsToRevert;
        
        public ContractRevertJob(Map<Id, Contract> contractsToRevert) {
            this.contractsToRevert = contractsToRevert;
        }
        
        public void execute(QueueableContext context) {
            if (contractsToRevert == null || contractsToRevert.isEmpty()) return;
            
            System.debug('=== REVERTING UNAUTHORIZED CHANGES ===');
            bypassValidation = true;
            
            try {
                List<Contract> contractsToUpdate = new List<Contract>();
                
                for (Id contractId : contractsToRevert.keySet()) {
                    Contract oldContract = contractsToRevert.get(contractId);
                    Contract revertContract = new Contract(Id = contractId);
                    revertContract.Status = oldContract.Status;
                    revertContract.Approval_Status__c = oldContract.Approval_Status__c;
                    contractsToUpdate.add(revertContract);
                }
                
                if (!contractsToUpdate.isEmpty()) {
                    Database.SaveResult[] results = Database.update(contractsToUpdate, false);
                    
                    Integer successCount = 0;
                    Integer failCount = 0;
                    
                    for (Integer i = 0; i < results.size(); i++) {
                        if (results[i].isSuccess()) {
                            successCount++;
                            System.debug('✓ Reverted: ' + contractsToUpdate[i].Id);
                        } else {
                            failCount++;
                            System.debug(LoggingLevel.ERROR, '✗ Failed to revert: ' + contractsToUpdate[i].Id);
                        }
                    }
                    
                    System.debug('=== REVERT SUMMARY: Success=' + successCount + ', Failed=' + failCount + ' ===');
                }
            } finally {
                bypassValidation = false;
            }
        }
    }
    
    /**
    * EMAIL METHOD - Sends emails to manager with PDF attachment
    */
    private static void sendEmails(List<Contract> contractList, String templateName) {
        try {
            System.debug('=== sendEmails START - Template: ' + templateName + ' ===');

            if (contractList == null || contractList.isEmpty()) {
                System.debug(LoggingLevel.WARN, 'No contracts provided.');
                return;
            }

            Set<Id> ownerIds = new Set<Id>();
            for (Contract c : contractList) {
                if (c.OwnerId != null) ownerIds.add(c.OwnerId);
            }

            if (ownerIds.isEmpty()) {
                System.debug(LoggingLevel.WARN, 'No owners found.');
                return;
            }

            Map<Id, User> ownerToManagerMap = new Map<Id, User>();
            List<User> owners = [
                SELECT Id, Name, ManagerId, Manager.Name, Manager.Email 
                FROM User 
                WHERE Id IN :ownerIds
                AND ManagerId != null
            ];

            for (User u : owners) {
                if (u.ManagerId != null && u.Manager != null && u.Manager.Email != null) {
                    ownerToManagerMap.put(u.Id, u.Manager);
                }
            }

            if (ownerToManagerMap.isEmpty()) {
                System.debug(LoggingLevel.WARN, 'No managers found.');
                return;
            }

            List<EmailTemplate> templates = [
                SELECT Id, DeveloperName
                FROM EmailTemplate 
                WHERE DeveloperName = :templateName
                LIMIT 1
            ];

            if (templates.isEmpty()) {
                System.debug(LoggingLevel.ERROR, '❌ Template NOT FOUND: ' + templateName);
                return;
            }

            Id templateId = templates[0].Id;
            System.debug('✓ Using Template: ' + templates[0].DeveloperName + ' (ID: ' + templateId + ')');

            List<Messaging.SingleEmailMessage> emails = new List<Messaging.SingleEmailMessage>();

            for (Contract c : contractList) {
                if (c.OwnerId == null || !ownerToManagerMap.containsKey(c.OwnerId)) continue;

                User manager = ownerToManagerMap.get(c.OwnerId);
                
                System.debug('Contract ' + c.ContractNumber + ' → Manager: ' + manager.Email);

                try {
                    Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
                    email.setToAddresses(new String[] { manager.Email });
                    email.setWhatId(c.Id);
                    email.setTargetObjectId(manager.Id);
                    email.setTreatTargetObjectAsRecipient(false);
                    email.setTemplateId(templateId);
                    email.setSaveAsActivity(false);
                    
                    System.debug('  Template=' + templateName + ', WhatId=' + c.Id + ', TargetId=' + manager.Id);

                    try {
                        PageReference pdfPage = Page.contractPdfViewer;
                        pdfPage.getParameters().put('id', c.Id);
                        Blob pdfBlob;
                        
                        if (Test.isRunningTest()) {
                            // In test context, use dummy PDF
                            pdfBlob = Blob.valueOf('Test PDF Content');
                        } else {
                            pdfBlob = pdfPage.getContentAsPDF();
                        }

                        Messaging.EmailFileAttachment attachment = new Messaging.EmailFileAttachment();
                        attachment.setFileName('Contract_' + c.ContractNumber + '.pdf');
                        attachment.setBody(pdfBlob);
                        attachment.setContentType('application/pdf');
                        email.setFileAttachments(new List<Messaging.EmailFileAttachment>{ attachment });
                        
                        System.debug('  ✓ PDF attached');
                    } catch (Exception pdfEx) {
                        System.debug(LoggingLevel.WARN, '  ⚠ PDF failed: ' + pdfEx.getMessage());
                    }

                    emails.add(email);

                } catch (Exception emailEx) {
                    System.debug(LoggingLevel.ERROR, '✗ Error: ' + emailEx.getMessage());
                }
            }

            if (!emails.isEmpty()) {
                System.debug('=== SENDING ' + emails.size() + ' EMAILS ===');
                
                Messaging.SendEmailResult[] results = Messaging.sendEmail(emails, false);
                Integer success = 0, failed = 0;

                for (Integer i = 0; i < results.size(); i++) {
                    if (results[i].isSuccess()) {
                        success++;
                        System.debug('✓ Email ' + (i+1) + ' sent');
                    } else {
                        failed++;
                        System.debug(LoggingLevel.ERROR, '✗ Email ' + (i+1) + ' failed');
                        for (Messaging.SendEmailError err : results[i].getErrors()) {
                            System.debug(LoggingLevel.ERROR, '  ' + err.getMessage());
                        }
                    }
                }

                System.debug('=== RESULT: Success=' + success + ', Failed=' + failed + ' ===');
            }

        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, '❌ ERROR: ' + e.getMessage() + ' (Line ' + e.getLineNumber() + ')');
        }
    }
    
    // ========== HELPER METHODS ==========
    
    private static Boolean isSystemAdministrator(Id userId) {
        try {
            User u = [SELECT Profile.Name FROM User WHERE Id = :userId LIMIT 1];
            return u.Profile.Name == 'System Administrator';
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Error checking System Admin: ' + e.getMessage());
            return false;
        }
    }
    
    private static void recallApprovals(Set<Id> contractIds) {
        List<ProcessInstanceWorkitem> workItems = [
            SELECT Id, ProcessInstance.TargetObjectId
            FROM ProcessInstanceWorkitem
            WHERE ProcessInstance.TargetObjectId IN :contractIds
            AND ProcessInstance.Status = 'Pending'
        ];
        
        System.debug('Found ' + workItems.size() + ' work items to recall');
        
        for (ProcessInstanceWorkitem item : workItems) {
            try {
                Approval.ProcessWorkitemRequest recallReq = new Approval.ProcessWorkitemRequest();
                recallReq.setAction('Removed');
                recallReq.setWorkitemId(item.Id);
                recallReq.setComments('Recalled by manager');
                
                Approval.ProcessResult result = Approval.process(recallReq);
                
                if (result.isSuccess()) {
                    System.debug('✓ Recalled approval: ' + item.ProcessInstance.TargetObjectId);
                } else {
                    System.debug(LoggingLevel.ERROR, '✗ Failed to recall: ' + item.ProcessInstance.TargetObjectId);
                }
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR, 'Exception recalling approval: ' + e.getMessage());
            }
        }
    }
    
    private static Boolean hasNonStatusFieldChanged(Contract newContract, Contract oldContract) {
        Map<String, Schema.SObjectField> fieldMap = Schema.SObjectType.Contract.fields.getMap();
        
        for (String fieldName : fieldMap.keySet()) {
            String lowerFieldName = fieldName.toLowerCase();
            
            if (isSystemField(lowerFieldName)) continue;
            if (lowerFieldName == 'status' || lowerFieldName == 'approval_status__c') continue;
            
            Object newValue = newContract.get(fieldName);
            Object oldValue = oldContract.get(fieldName);
            
            if (newValue != oldValue) {
                if (newValue == null || oldValue == null || String.valueOf(newValue) != String.valueOf(oldValue)) {
                    System.debug('Field changed: ' + fieldName + ' (' + oldValue + ' → ' + newValue + ')');
                    return true;
                }
            }
        }
        return false;
    }
    
    private static Boolean isSystemField(String fieldName) {
        Set<String> systemFields = new Set<String>{
            'id', 'createddate', 'createdbyid', 'lastmodifieddate', 
            'lastmodifiedbyid', 'systemmodstamp', 'lastvieweddate', 
            'lastreferenceddate', 'isdeleted'
        };
        return systemFields.contains(fieldName.toLowerCase());
    }
    
    private static Map<Id, Id> getOwnerManagerMap(Set<Id> ownerIds) {
        Map<Id, Id> ownerToManagerMap = new Map<Id, Id>();
        
        if (ownerIds == null || ownerIds.isEmpty()) {
            return ownerToManagerMap;
        }
        
        try {
            List<User> users = [
                SELECT Id, ManagerId 
                FROM User 
                WHERE Id IN :ownerIds
            ];
            
            for (User u : users) {
                ownerToManagerMap.put(u.Id, u.ManagerId);
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Error querying managers: ' + e.getMessage());
        }
        
        return ownerToManagerMap;
    }
}