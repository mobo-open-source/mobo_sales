# Mobo Sales for Odoo

![Flutter](https://img.shields.io/badge/Flutter-%2302569B.svg?style=for-the-badge&logo=Flutter&logoColor=white)
![Dart](https://img.shields.io/badge/Dart-0175C2?style=for-the-badge&logo=dart&logoColor=white)
![Android](https://img.shields.io/badge/Android-3DDC84?style=for-the-badge&logo=android&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-000000?style=for-the-badge&logo=ios&logoColor=white)
![Odoo](https://img.shields.io/badge/Odoo-14--19-875A7B.svg?style=for-the-badge&logo=odoo&logoColor=white)
![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg?style=for-the-badge)

Mobo Sales for Odoo is a Flutter app for Android and iOS that brings Odoo Sales to the phone. Sales teams can manage customers, quotations, products, invoices and deliveries from the field. Data is read from and written to the Odoo server directly, so nothing waits for a sync.

##  Key Features

The app has five tabs: **Dashboard**, **Customers**, **Quotations**, **Products** and **Invoices**.

###  Identity & Access
- **Secure Login**: Enter the server URL, pick a database and sign in with Odoo session authentication.
- **2FA Support**: Two-factor (TOTP) codes for accounts that have it enabled.
- **Password Reset**: Request a password reset from the login screen.
- **Switch Account**: Save several accounts and switch between them.
- **App Lock**: Lock the app behind fingerprint or Face ID.
- **Sales Access Check**: Only internal users with Sales access can sign in (see [Backend Setup](#1-backend-setup-odoo)).

###  Dashboard
- Revenue line chart and product performance bar chart.
- Shortcuts to the other areas of the app, including Stock Check.

###  Customers
- Create, edit and browse customer records.
- **Business Card Scan**: Fill in a new customer from a photo of their business card (on-device OCR with Google ML Kit).
- **Maps**: Set and view a customer's location on an interactive map.

###  Quotations & Sales Orders
- Create, edit and confirm quotations and sales orders.
- **Digital Signatures**: Capture the customer's signature on the quotation.
- **PDF & Email**: Preview the quotation PDF and send it by email through Odoo.
- **Deliveries**: Open the deliveries of an order and see Odoo's delivery status.

###  Products & Stock
- **Product Catalog**: Search with filters and categories, with stock levels shown.
- **Barcode Scanning**: Find a product by scanning its barcode in the product list, in Stock Check, or when creating a product.
- **Voice Search**: Search products by speaking.
- **Create Products** and view a product's **sales history**.
- **Stock Check**: Stock on hand per product and variant, with inventory details.

###  Invoices & Payments
- Create invoices and view their details.
- **Record Payment**: Uses Odoo's own Pay wizard, so the proposed amount, memo and payment difference match the web client.
- **Payments**: View an invoice's payments and the amount still due.
- **PDF & Email**: Preview the invoice PDF and send it by email.

###  System & Integration
- **Multi-Company**: Switch between the companies the user is allowed in.
- **Live Data**: All reads and writes go directly to the Odoo server.
- **Version Handling**: Differences between Odoo versions are handled inside the app (see `lib/utils/odoo_version.dart` and `lib/services/odoo_compat.dart`).
- **User Permissions**: Odoo's access rights decide what each user can see and do.

##  App Demo

[![Mobo Sales Demo](https://img.youtube.com/vi/CAf-KK6uCB8/maxresdefault.jpg)](https://www.youtube.com/watch?v=CAf-KK6uCB8)

*Click the image above to watch the Mobo Sales demo on YouTube.*

##  Technology Stack

- **Frontend**: Flutter (Dart)
- **Backend**: Odoo JSON-RPC (`/web/session/*`, `/web/dataset/call_kw`)
- **Authentication**: Odoo session authentication, with 2FA
- **State Management**: Provider
- **Structure**: `lib/screens` (UI), `lib/providers` (state), `lib/services` (Odoo calls), `lib/models`
- **Local Storage**: Shared Preferences & Path Provider
- **OCR**: Google ML Kit Text Recognition (on-device)

##  Platform Support

- **Android**: 7.0 (API level 24) and above
- **iOS**: 15.5 and above

### Permissions
The app may request:
- **Internet Access**: To talk to the Odoo server.
- **Camera**: For barcode scanning, business card scanning and photos.
- **Photos / Storage**: To pick images and save documents.
- **Location**: To set and show customer locations on the map.
- **Microphone & Speech Recognition**: For voice search.
- **Biometrics**: For the app lock.

##  Getting Started

### Prerequisites
- [Flutter SDK](https://docs.flutter.dev/get-started/install) with Dart 3.9 or later
- Odoo Instance (v14 or higher recommended)
- Android Studio / VS Code

### Installation

#### 1. Backend Setup (Odoo)
No custom modules are needed. On the Odoo database:
- Install the **Sales** app (`sale_management`).
- Give each user of the app Sales access: in their user form, set **Sales** to *User: Own Documents Only* or higher. Users must be internal users; portal users cannot sign in.
- Note your server URL, database name and user credentials.

#### 2. Mobile App Setup
```bash
# Clone the repository
git clone https://github.com/mobo-open-source/mobo_sales.git
cd mobo_sales

# Install dependencies
flutter pub get

# Run the application
flutter run
```

### Server Configuration
Nothing needs to be configured in the code. The server URL and database are entered on the login screen and saved with the account.

### Build Release

**Android**
```bash
flutter build apk --release
```

**iOS**
```bash
flutter build ios --release
```

##  Usage
1. Launch Mobo Sales on your device.
2. Enter your **Odoo Server URL**.
3. Select your **Database** from the list.
4. Log in with your **Odoo Credentials** (and your 2FA code if asked).
5. Start managing your sales!

##  Troubleshooting

- **Login Failed**: Check the server URL (including `https://`) and the database name, and that the credentials work in the Odoo web client.
- **Access refused after login**: Check that the Sales app is installed on the database and that the user is an internal user with Sales access.
- **No Data Loading**: Check your internet connection and that the server is reachable from the device.
- **Session expired**: Log in again. Your saved account stays on the device.

##  Roadmap
- **Voice-Powered Sales**: Create whole quotations by voice.
- **Offline Mode**: Work without a connection and sync later.
- **More Dashboard Analytics**: More sales performance charts.
- **Barcode in Quotations**: Scan products straight into a quotation, and scan several in a row.

##  Contributing
Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). Report security problems as described in [SECURITY.md](SECURITY.md).

##  License
See the [LICENSE](LICENSE) file for the main license and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for details on included dependencies and their respective licenses.

##  Maintainers
**Team Mobo at Cybrosys Technologies**
- Email: [mobo@cybrosys.com](mailto:mobo@cybrosys.com)
- Website: [cybrosys.com](https://www.cybrosys.com)
