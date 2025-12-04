-- 1. Clean up previous objects (if any)
BEGIN
    EXECUTE IMMEDIATE 'DROP TABLE transaction_log CASCADE CONSTRAINTS';
    EXECUTE IMMEDIATE 'DROP TABLE accounts CASCADE CONSTRAINTS';
    EXECUTE IMMEDIATE 'DROP TABLE customers CASCADE CONSTRAINTS';
    EXECUTE IMMEDIATE 'DROP SEQUENCE cust_seq';
    EXECUTE IMMEDIATE 'DROP SEQUENCE acc_seq';
    EXECUTE IMMEDIATE 'DROP SEQUENCE trans_seq';
EXCEPTION
    WHEN OTHERS THEN NULL; -- Ignore errors if objects don't exist
END;
/

-- 2. Create Sequences for Auto-IDs
CREATE SEQUENCE cust_seq START WITH 1001 INCREMENT BY 1;
CREATE SEQUENCE acc_seq START WITH 5001 INCREMENT BY 1;
CREATE SEQUENCE trans_seq START WITH 100001 INCREMENT BY 1;

-- 3. Create Customers Table
--------------------------------------------------------------------------------------------
CREATE TABLE customers (
    customer_id NUMBER PRIMARY KEY,
    first_name  VARCHAR2(50),
    last_name   VARCHAR2(50),
    email       VARCHAR2(100) UNIQUE,
    phone       VARCHAR2(15),
    created_at  DATE DEFAULT SYSDATE
);

-- 4. Create Accounts Table
CREATE TABLE accounts (
    account_id   NUMBER PRIMARY KEY,
    customer_id  NUMBER REFERENCES customers(customer_id),
    account_type VARCHAR2(20) CHECK (account_type IN ('SAVINGS', 'CURRENT')),
    balance      NUMBER(15, 2) DEFAULT 0 CHECK (balance >= 0),
    status       VARCHAR2(10) DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'CLOSED')),
    updated_at   TIMESTAMP
);

-- 5. Create Transaction History Table (The Ledger)
CREATE TABLE transaction_log (
    trans_id     NUMBER PRIMARY KEY,
    account_id   NUMBER REFERENCES accounts(account_id),
    trans_type   VARCHAR2(20) CHECK (trans_type IN ('DEPOSIT', 'WITHDRAWAL', 'TRANSFER_IN', 'TRANSFER_OUT')),
    amount       NUMBER(15, 2),
    trans_date   TIMESTAMP DEFAULT SYSTIMESTAMP,
    description  VARCHAR2(200)
);

CREATE OR REPLACE TRIGGER trg_account_audit
BEFORE UPDATE OF balance ON accounts
FOR EACH ROW
BEGIN
    :NEW.updated_at := SYSTIMESTAMP;
END;


CREATE OR REPLACE PACKAGE pkg_bank_core AS
    -- Custom Exceptions
    e_insufficient_funds EXCEPTION;
    e_account_inactive   EXCEPTION;
    e_account_not_found  EXCEPTION;

    -- Procedures
    PROCEDURE create_customer(
        p_fname IN VARCHAR2, 
        p_lname IN VARCHAR2, 
        p_email IN VARCHAR2, 
        p_phone IN VARCHAR2,
        p_cust_id OUT NUMBER
    );

    PROCEDURE open_account(
        p_cust_id IN NUMBER, 
        p_type IN VARCHAR2, 
        p_initial_dep IN NUMBER,
        p_acc_id OUT NUMBER
    );

    PROCEDURE deposit_money(
        p_acc_id IN NUMBER, 
        p_amount IN NUMBER, 
        p_desc IN VARCHAR2 DEFAULT 'Cash Deposit'
    );

    PROCEDURE withdraw_money(
        p_acc_id IN NUMBER, 
        p_amount IN NUMBER, 
        p_desc IN VARCHAR2 DEFAULT 'ATM Withdrawal'
    );

    PROCEDURE transfer_funds(
        p_src_acc_id IN NUMBER, 
        p_dest_acc_id IN NUMBER, 
        p_amount IN NUMBER
    );
    
    FUNCTION get_balance(p_acc_id IN NUMBER) RETURN NUMBER;
END pkg_bank_core;


CREATE OR REPLACE PACKAGE BODY pkg_bank_core AS

    -- 1. Create New Customer
    PROCEDURE create_customer(
        p_fname IN VARCHAR2, p_lname IN VARCHAR2, 
        p_email IN VARCHAR2, p_phone IN VARCHAR2,
        p_cust_id OUT NUMBER
    ) IS
    BEGIN
        p_cust_id := cust_seq.NEXTVAL;
        INSERT INTO customers (customer_id, first_name, last_name, email, phone)
        VALUES (p_cust_id, p_fname, p_lname, p_email, p_phone);
        COMMIT;
        DBMS_OUTPUT.PUT_LINE('Customer created. ID: ' || p_cust_id);
    EXCEPTION
        WHEN DUP_VAL_ON_INDEX THEN
            DBMS_OUTPUT.PUT_LINE('Error: Email already exists.');
    END;

    -- 2. Open Account
    PROCEDURE open_account(
        p_cust_id IN NUMBER, p_type IN VARCHAR2, 
        p_initial_dep IN NUMBER, p_acc_id OUT NUMBER
    ) IS
    BEGIN
        p_acc_id := acc_seq.NEXTVAL;
        INSERT INTO accounts (account_id, customer_id, account_type, balance)
        VALUES (p_acc_id, p_cust_id, p_type, p_initial_dep);
        
        -- Log initial deposit
        IF p_initial_dep > 0 THEN
            INSERT INTO transaction_log VALUES (trans_seq.NEXTVAL, p_acc_id, 'DEPOSIT', p_initial_dep, SYSTIMESTAMP, 'Opening Balance');
        END IF;
        
        COMMIT;
        DBMS_OUTPUT.PUT_LINE('Account ' || p_acc_id || ' opened for Customer ' || p_cust_id);
    END;

    -- 3. Deposit Money
    PROCEDURE deposit_money(
        p_acc_id IN NUMBER, p_amount IN NUMBER, p_desc IN VARCHAR2
    ) IS
    BEGIN
        UPDATE accounts SET balance = balance + p_amount 
        WHERE account_id = p_acc_id;
        
        IF SQL%ROWCOUNT = 0 THEN RAISE e_account_not_found; END IF;

        INSERT INTO transaction_log VALUES (trans_seq.NEXTVAL, p_acc_id, 'DEPOSIT', p_amount, SYSTIMESTAMP, p_desc);
        COMMIT;
        DBMS_OUTPUT.PUT_LINE('Deposited ' || p_amount || ' into Account ' || p_acc_id);
    EXCEPTION
        WHEN e_account_not_found THEN
            DBMS_OUTPUT.PUT_LINE('Error: Account ID not found.');
    END;

    -- 4. Withdraw Money
    PROCEDURE withdraw_money(
        p_acc_id IN NUMBER, p_amount IN NUMBER, p_desc IN VARCHAR2
    ) IS
        v_bal NUMBER;
    BEGIN
        -- Check Balance first (Lock row for consistency)
        SELECT balance INTO v_bal FROM accounts WHERE account_id = p_acc_id FOR UPDATE;
        
        IF v_bal < p_amount THEN
            RAISE e_insufficient_funds;
        END IF;

        UPDATE accounts SET balance = balance - p_amount 
        WHERE account_id = p_acc_id;

        INSERT INTO transaction_log VALUES (trans_seq.NEXTVAL, p_acc_id, 'WITHDRAWAL', p_amount, SYSTIMESTAMP, p_desc);
        COMMIT;
        DBMS_OUTPUT.PUT_LINE('Withdrawn ' || p_amount || ' from Account ' || p_acc_id);
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            DBMS_OUTPUT.PUT_LINE('Error: Account ID not found.');
        WHEN e_insufficient_funds THEN
            DBMS_OUTPUT.PUT_LINE('Error: Insufficient Funds. Current Balance: ' || v_bal);
    END;

    -- 5. Transfer Funds (Atomic Transaction)
    PROCEDURE transfer_funds(
        p_src_acc_id IN NUMBER, p_dest_acc_id IN NUMBER, p_amount IN NUMBER
    ) IS
        v_src_bal NUMBER;
    BEGIN
        -- Lock both accounts to prevent race conditions
        SELECT balance INTO v_src_bal FROM accounts WHERE account_id = p_src_acc_id FOR UPDATE;
        
        -- Verify source account has funds
        IF v_src_bal < p_amount THEN
            RAISE e_insufficient_funds;
        END IF;
        
        -- Check if destination exists
        DECLARE
            v_dummy NUMBER;
        BEGIN
            SELECT 1 INTO v_dummy FROM accounts WHERE account_id = p_dest_acc_id FOR UPDATE;
        EXCEPTION
            WHEN NO_DATA_FOUND THEN RAISE e_account_not_found;
        END;

        -- 1. Debit Source
        UPDATE accounts SET balance = balance - p_amount WHERE account_id = p_src_acc_id;
        INSERT INTO transaction_log VALUES (trans_seq.NEXTVAL, p_src_acc_id, 'TRANSFER_OUT', p_amount, SYSTIMESTAMP, 'Transfer to '||p_dest_acc_id);

        -- 2. Credit Destination
        UPDATE accounts SET balance = balance + p_amount WHERE account_id = p_dest_acc_id;
        INSERT INTO transaction_log VALUES (trans_seq.NEXTVAL, p_dest_acc_id, 'TRANSFER_IN', p_amount, SYSTIMESTAMP, 'Transfer from '||p_src_acc_id);

        COMMIT;
        DBMS_OUTPUT.PUT_LINE('Success: Transferred ' || p_amount || ' from ' || p_src_acc_id || ' to ' || p_dest_acc_id);

    EXCEPTION
        WHEN e_insufficient_funds THEN
            ROLLBACK;
            DBMS_OUTPUT.PUT_LINE('Transfer Failed: Insufficient funds.');
        WHEN e_account_not_found THEN
            ROLLBACK;
            DBMS_OUTPUT.PUT_LINE('Transfer Failed: Invalid Account ID.');
        WHEN OTHERS THEN
            ROLLBACK;
            DBMS_OUTPUT.PUT_LINE('Transfer Failed: ' || SQLERRM);
    END;

    -- 6. Get Balance Function
    FUNCTION get_balance(p_acc_id IN NUMBER) RETURN NUMBER IS
        v_bal NUMBER;
    BEGIN
        SELECT balance INTO v_bal FROM accounts WHERE account_id = p_acc_id;
        RETURN v_bal;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN RETURN NULL;
    END;

END pkg_bank_core;



SET SERVEROUTPUT ON;

DECLARE
    v_cust1_id NUMBER;
    v_cust2_id NUMBER;
    v_acc1_id  NUMBER;
    v_acc2_id  NUMBER;
BEGIN
    DBMS_OUTPUT.PUT_LINE('--- BANKING SYSTEM SIMULATION STARTED ---');

    -- 1. Create Two Customers
    pkg_bank_core.create_customer('John', 'Doe', 'john@example.com', '555-0101', v_cust1_id);
    pkg_bank_core.create_customer('Jane', 'Smith', 'jane@example.com', '555-0202', v_cust2_id);

    -- 2. Open Accounts
    pkg_bank_core.open_account(v_cust1_id, 'SAVINGS', 1000, v_acc1_id); -- John puts $1000
    pkg_bank_core.open_account(v_cust2_id, 'CURRENT', 0, v_acc2_id);    -- Jane starts with $0

    -- 3. Perform Transactions
    pkg_bank_core.deposit_money(v_acc1_id, 500, 'Salary Bonus');       -- John: $1500
    pkg_bank_core.withdraw_money(v_acc1_id, 200, 'Grocery');           -- John: $1300
    
    -- 4. Transfer Money (Real-time check)
    DBMS_OUTPUT.PUT_LINE('--- Initiating Transfer ---');
    pkg_bank_core.transfer_funds(v_acc1_id, v_acc2_id, 300);           -- John: $1000, Jane: $300
    
    -- 5. Test Insufficient Funds
    pkg_bank_core.withdraw_money(v_acc1_id, 5000, 'Buying Car');       -- Should fail

    -- 6. Final Report
    DBMS_OUTPUT.PUT_LINE('--- FINAL BALANCES ---');
    DBMS_OUTPUT.PUT_LINE('Account ' || v_acc1_id || ' Balance: $' || pkg_bank_core.get_balance(v_acc1_id));
    DBMS_OUTPUT.PUT_LINE('Account ' || v_acc2_id || ' Balance: $' || pkg_bank_core.get_balance(v_acc2_id));
END;
